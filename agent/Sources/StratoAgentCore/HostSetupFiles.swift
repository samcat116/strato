import Foundation

/// The files that the installer writes and `strato-agent` keeps up to date.
/// `install.sh` has a copy of each one, because it works without the agent.
/// HostSetupFilesTests compares the two.
enum HostSetupFiles {
    /// Keys of a unit whose values are lists, in which every word counts.
    static let unitLists: Set<String> = ["After", "Wants", "Requires", "WantedBy"]

    static let agentMetricsAddress = "127.0.0.1:4318"

    /// - Parameters:
    ///   - run: The command line, which names this host's agent.
    ///   - libvirtSocket: The unit that qemu:///system answers on, if known.
    static func agentUnit(run: String, repository: String, libvirtSocket: String?, usesOVN: Bool) -> String {
        let socket = libvirtSocket.map { " \($0)" } ?? ""
        let after = "network-online.target spire-agent.service\(socket)\(usesOVN ? " frr.service" : "")"
        return """
            [Unit]
            Description=Strato Agent
            Documentation=https://github.com/\(repository)/blob/main/docs/deployment/agents.md
            After=\(after)
            Wants=network-online.target\(socket)
            Requires=spire-agent.service

            [Service]
            ExecStart=\(run)
            Restart=on-failure
            RestartSec=10
            # The agent manages VMs, TAP devices, and KVM, so it needs broad host access;
            # avoid the aggressive sandbox directives that would break those.
            #
            # KillMode=process is load-bearing, not a tuning knob. Hypervisor processes
            # (QEMU, Firecracker) are spawned as children of the agent and therefore live
            # in this unit's cgroup; the default KillMode=control-group signals the whole
            # cgroup on stop, so every restart — including the automatic one from
            # Restart=on-failure — would SIGKILL every VM on the host. VMs are meant to
            # outlive the agent: the persisted VM manifest exists precisely so a restarted
            # agent re-adopts the hypervisor processes it left running. Signal only the
            # agent itself.
            KillMode=process
            # Each connection from a guest to the site's S3 gateway takes two.
            LimitNOFILE=8192:524288
            # Graceful shutdown takes seconds. Don't sit in final-sigterm for the 90s
            # default if something in the process ever fails to exit.
            TimeoutStopSec=30

            [Install]
            WantedBy=multi-user.target

            """
    }

    static func spireUnit(binDirectory: String) -> String {
        """
        [Unit]
        Description=SPIRE Agent
        After=network-online.target frr.service
        Wants=network-online.target

        [Service]
        ExecStart=\(binDirectory)/spire-agent run -config \(HostSetupPaths.spireConfig)
        Restart=on-failure
        RestartSec=5

        [Install]
        WantedBy=multi-user.target

        """
    }

    static func helperUnit(binDirectory: String) -> String {
        """
        [Unit]
        Description=SPIFFE Helper (SVID files for Alloy)
        After=spire-agent.service
        Wants=spire-agent.service

        [Service]
        ExecStart=\(binDirectory)/spiffe-helper -config \(HostSetupPaths.helperConfig)
        Restart=on-failure
        RestartSec=5

        [Install]
        WantedBy=multi-user.target

        """
    }

    static let alloyUnit = """
        [Unit]
        Description=Grafana Alloy (Strato host telemetry)
        After=network-online.target spiffe-helper.service
        Wants=network-online.target spiffe-helper.service

        [Service]
        ExecStart=\(HostSetupPaths.alloy) run \(HostSetupPaths.alloyConfig) --storage.path=\(HostSetupPaths.state)/alloy --server.http.listen-addr=127.0.0.1:12346
        Restart=on-failure
        RestartSec=5

        [Install]
        WantedBy=multi-user.target

        """

    static let helperConfig = """
        # Written by install.sh: materializes this node's SVID as PEM files for Alloy.
        agent_address = "/var/run/spire/sockets/workload.sock"
        cert_dir = "\(HostSetupPaths.state)/alloy/certs"
        svid_file_name = "svid.pem"
        svid_key_file_name = "svid_key.pem"
        svid_bundle_file_name = "bundle.pem"
        # Write the federated domains' roots into bundle.pem alongside our own.
        # Alloy pushes to the control plane's Envoy listener. If the control plane is in
        # another trust domain than this node, our own roots cannot verify that peer:
        # without this, telemetry mTLS fails with an unknown-CA error while the agent's
        # own WebSocket keeps working.
        include_federated_domains = true
        daemon_mode = true

        """

    /// The part of `config.alloy` that receives the agent's own metrics.
    static let alloyAgentReceiver = """
        // The agent's own measurements: how long its work takes and how often it fails.
        // The agent sends them here, on this host only, and needs no credentials for it.
        otelcol.receiver.otlp "strato_agent" {
          http {
            endpoint = "\(agentMetricsAddress)"
          }

          output {
            metrics = [otelcol.exporter.prometheus.strato_agent.input]
          }
        }

        otelcol.exporter.prometheus "strato_agent" {
          include_scope_labels = false
          forward_to           = [prometheus.remote_write.strato.receiver]
        }

        """

    /// - Parameters:
    ///   - ingest: Where the control plane takes metrics and logs.
    static func alloyConfig(ingest: String, agentName: String) -> String {
        let certificates = "\(HostSetupPaths.state)/alloy/certs"
        return """
            // Written by install.sh; edit freely — re-runs keep your changes.
            //
            // Host telemetry for the Strato control plane. Authentication is SPIFFE mTLS:
            // the cert files below are this node's SVID, kept fresh by spiffe-helper and
            // re-read by Alloy on every TLS handshake, so SVID rotation needs no reload.

            prometheus.exporter.unix "host" { }

            prometheus.scrape "host" {
              targets         = prometheus.exporter.unix.host.targets
              forward_to      = [prometheus.remote_write.strato.receiver]
              scrape_interval = "15s"
            }

            \(alloyAgentReceiver.trimmingCharacters(in: .newlines))

            prometheus.remote_write "strato" {
              endpoint {
                url = "\(ingest)/ingest/metrics"

                tls_config {
                  cert_file = "\(certificates)/svid.pem"
                  key_file  = "\(certificates)/svid_key.pem"
                  ca_file   = "\(certificates)/bundle.pem"
                }
              }

              external_labels = {
                agent = "\(agentName)",
              }
            }

            loki.source.journal "strato_agent" {
              matches    = "_SYSTEMD_UNIT=strato-agent.service"
              labels     = { job = "node-journal", unit = "strato-agent" }
              forward_to = [loki.write.strato.receiver]
            }

            loki.source.journal "spire_agent" {
              matches    = "_SYSTEMD_UNIT=spire-agent.service"
              labels     = { job = "node-journal", unit = "spire-agent" }
              forward_to = [loki.write.strato.receiver]
            }

            loki.write "strato" {
              endpoint {
                url = "\(ingest)/ingest/logs"

                tls_config {
                  cert_file = "\(certificates)/svid.pem"
                  key_file  = "\(certificates)/svid_key.pem"
                  ca_file   = "\(certificates)/bundle.pem"
                }
              }

              external_labels = {
                agent = "\(agentName)",
              }
            }

            """
    }

    /// Has the agent send its metrics to Alloy.
    static let agentTelemetryDropIn = """
        # Written by install.sh: sends the agent's own metrics to Alloy on this host.
        # A setting here wins over [telemetry] in the agent's config. To use that
        # section's otlp_endpoint instead, set it and re-run the installer, or remove
        # this file.
        [Service]
        Environment=TELEMETRY_OTLP_ENDPOINT=http://\(agentMetricsAddress)

        """

    static let needrestart = """
        # Written by Strato's install.sh, which replaces this file when it runs again.
        # needrestart still lists these services, but no longer restarts them by itself.
        $nrconf{override_rc}{qr(^strato-)} = 0;
        $nrconf{override_rc}{qr(^spire-agent)} = 0;
        $nrconf{override_rc}{qr(^(openvswitch|ovs|ovn))} = 0;

        """

    static let unattendedUpgrades = """
        // Written by Strato's install.sh, which replaces this file when it runs again.
        // Updating these can interrupt the network of running VMs, so they wait for
        // someone to install them: see "Updating host packages" in
        // docs/deployment/agents.md. Each line matches the start of a package's name.
        Unattended-Upgrade::Package-Blacklist {
          "openvswitch-";
          "ovn-";
          "frr";
        };

        """

    /// Set for apt while it updates packages, and so for the scripts in them.
    static let servicePolicyVariable = "STRATO_HOST_SETUP"

    /// Asked by the scripts of a package before they stop or start a service. In
    /// place only while Open vSwitch is updated. One that an interrupted run left
    /// behind still asks the policy that the host had before.
    static let servicePolicy = """
        #!/bin/sh
        # Written by strato-agent, which removes this file again. While it updates Open
        # vSwitch, the package must not restart it: the VMs' network would stop for
        # longer than with the reload that comes afterwards.
        if [ -n "$\(servicePolicyVariable)" ]; then
          case "$1" in openvswitch-switch* | ovs*) exit 101 ;; esac
        fi
        own="${0%/*}/\((HostSetupPaths.ownServicePolicy as NSString).lastPathComponent)"
        [ -x "$own" ] && exec "$own" "$@"
        exit 0

        """

    /// Lets QEMU read the ceph.conf of a volume, which is in the agent's tree.
    static let appArmorRule = "\(HostSetupPaths.state)/ceph/*/*/ceph.conf r,"
}

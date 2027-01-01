import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Load balancer backend admission")
struct LoadBalancerBackendAdmissionTests {
    private static func backend(_ address: String, vm: UUID = UUID()) -> DesiredLoadBalancerBackend {
        DesiredLoadBalancerBackend(
            id: UUID(), ipAddress: address, vmId: vm, nicIndex: 0, networkId: UUID(), healthCheckSourceIP: "10.0.0.1")
    }

    private let old = backend("10.0.0.11")
    private let new = backend("10.0.0.12")

    private func desired(
        _ backends: [DesiredLoadBalancerBackend], ports: [(Int, Int)] = [(80, 8080)], checked: Bool = true
    ) -> DesiredLoadBalancer {
        DesiredLoadBalancer(
            id: UUID(), name: "web", vip: "10.0.0.250", protocolName: "tcp", generation: 1,
            healthCheck: .init(
                enabled: checked, intervalSeconds: 5, timeoutSeconds: 2, successThreshold: 2, failureThreshold: 3),
            listeners: ports.map { .init(id: UUID(), port: $0.0, backendPort: $0.1) },
            backends: backends)
    }

    private func row(
        _ vips: [String: String], mapping backends: [DesiredLoadBalancerBackend] = [], waiting: String? = nil
    ) -> LoadBalancerBackendAdmission.Row {
        .init(
            vips: vips,
            portMappings: Dictionary(
                uniqueKeysWithValues: backends.map {
                    ($0.ipAddress, "\(OVNNaming.vmPortName(vmId: $0.vmID, nicIndex: 0)):10.0.0.1")
                }),
            waiting: waiting)
    }

    private func monitor(
        _ backend: DesiredLoadBalancerBackend, port: Int, _ status: String?
    ) -> LoadBalancerServiceMonitorObservation {
        .init(
            monitorType: "load-balancer", ipAddress: backend.ipAddress, port: port, protocolName: "tcp",
            logicalPort: OVNNaming.vmPortName(vmId: backend.vmID, nicIndex: 0), sourceIP: "10.0.0.1", status: status)
    }

    @Test("A new backend waits next to one that already serves")
    func newBackendWaits() {
        let admission = LoadBalancerBackendAdmission(
            desired: desired([old, new]), row: row(["10.0.0.250:80": "10.0.0.11:8080"], mapping: [old]))
        #expect(admission.waiting == ["10.0.0.12"])
        #expect(admission.checkVIPs(for: desired([old, new])) == ["10.0.0.250:65535": "10.0.0.12:8080"])
    }

    @Test("Every backend of a new load balancer waits")
    func newLoadBalancer() {
        let admission = LoadBalancerBackendAdmission(desired: desired([old, new]), row: nil)
        #expect(admission.note == "10.0.0.11,10.0.0.12")
    }

    @Test("A backend on a check port goes on waiting after an agent restart")
    func restart() {
        let current = row(
            ["10.0.0.250:80": "10.0.0.11:8080", "10.0.0.250:65535": "10.0.0.12:8080"], mapping: [old, new],
            waiting: "10.0.0.12")
        #expect(LoadBalancerBackendAdmission(desired: desired([old, new]), row: current).waiting == ["10.0.0.12"])
    }

    @Test("Turning health checks on or changing a port doesn't take serving backends away")
    func servingBackendsStay() {
        let uncheckedRow = row(["10.0.0.250:80": "10.0.0.11:8080,10.0.0.12:8080"])
        #expect(LoadBalancerBackendAdmission(desired: desired([old, new]), row: uncheckedRow) == .open)
        let checkedRow = row(["10.0.0.250:80": "10.0.0.11:8080"], mapping: [old])
        #expect(LoadBalancerBackendAdmission(desired: desired([old], ports: [(81, 9090)]), row: checkedRow) == .open)
    }

    @Test("A new VM with the address of an old backend waits")
    func reusedAddress() {
        let successor = Self.backend("10.0.0.11")
        let current = row(["10.0.0.250:80": "10.0.0.11:8080"], mapping: [old])
        #expect(LoadBalancerBackendAdmission(desired: desired([successor]), row: current).waiting == ["10.0.0.11"])
    }

    @Test("An address that only starts like a serving one waits")
    func similarAddress() {
        let short = Self.backend("10.0.0.1")
        let current = row(["10.0.0.250:80": "10.0.0.11:8080"], mapping: [old])
        #expect(
            LoadBalancerBackendAdmission(desired: desired([old, short]), row: current).waiting == ["10.0.0.1"])
    }

    @Test("Nobody waits without health checks, or when OVN can't check")
    func nothingToWaitFor() {
        #expect(LoadBalancerBackendAdmission(desired: desired([new], checked: false), row: nil) == .open)
        let outside = DesiredLoadBalancerBackend(id: UUID(), ipAddress: "192.0.2.40")
        #expect(LoadBalancerBackendAdmission(desired: desired([outside]), row: nil) == .open)
    }

    @Test("Any result lets a backend in, but only once every port has one", arguments: ["online", "offline"])
    func admits(status: String) {
        let desired = desired([old, new], ports: [(80, 8080), (443, 8443)])
        var admission = LoadBalancerBackendAdmission(desired: desired, row: nil)
        var monitors = [
            monitor(old, port: 8080, "online"), monitor(old, port: 8443, nil),
            monitor(new, port: 8080, status),
            // Left behind by another VM that had this address.
            monitor(Self.backend("10.0.0.12"), port: 8443, "online"),
        ]
        #expect(admission.admit(desired, checkedBy: monitors).isEmpty)
        monitors.append(monitor(new, port: 8443, status))
        #expect(admission.admit(desired, checkedBy: monitors) == ["10.0.0.12"])
        #expect(admission.waiting == ["10.0.0.11"])
    }

    @Test("Check ports stay clear of the listeners")
    func checkPorts() {
        let desired = desired([new], ports: [(65_535, 8080), (65_533, 8443), (80, 8080)])
        let admission = LoadBalancerBackendAdmission(desired: desired, row: nil)
        #expect(
            admission.checkVIPs(for: desired) == [
                "10.0.0.250:65534": "10.0.0.12:8080", "10.0.0.250:65532": "10.0.0.12:8443",
            ])
    }
}

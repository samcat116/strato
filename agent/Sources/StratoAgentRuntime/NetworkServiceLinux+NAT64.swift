import Foundation
import Logging
import StratoAgentCore
import StratoShared

#if os(Linux)
extension NetworkServiceLinux {
    private static let unitPath = "/etc/systemd/system/" + NAT64.unit

    static var ownsTranslatorUnit: Bool { NAT64.ownsUnit(at: unitPath) }

    func translatorHealth() async -> HostUplinkStatus? { translatorStatus }

    /// Run even when the desired state hasn't changed, before the read-only dependency inspection.
    /// Nil while nothing asks for a translator here, which is no failure.
    func translatorReady() async -> Bool? {
        await translatorReady(
            readDefaults: { try await $0.readTranslatorDefaults() },
            checkLocal: { await $0.checkTranslator() },
            apply: { await $0.applyTranslator() })
    }

    func translatorReady(
        readDefaults: @escaping @Sendable (isolated NetworkServiceLinux) async throws -> String,
        checkLocal: @escaping @Sendable (isolated NetworkServiceLinux) async -> Void,
        apply: @escaping @Sendable (isolated NetworkServiceLinux) async -> Void
    ) async -> Bool? {
        if let translatorTask {
            await translatorTask.value
        } else if translatorStatus == .ready || isTranslatorWaitingForRoute {
            await runTranslatorTask {
                await self.refreshTranslator(readDefaults: readDefaults, checkLocal: checkLocal, apply: apply)
            }
        }
        guard siteUplink?.translation.runTranslator == true else { return nil }
        return switch translatorStatus {
        case nil, .notNeeded: nil
        case .ready: true
        case .failed: false
        }
    }

    private func readTranslatorDefaults() async throws -> String {
        try await run("ip", ["-j", "-4", "route", "show", "default"])
    }

    private func refreshTranslator(
        readDefaults: @Sendable (isolated NetworkServiceLinux) async throws -> String,
        checkLocal: @Sendable (isolated NetworkServiceLinux) async -> Void,
        apply: @Sendable (isolated NetworkServiceLinux) async -> Void
    ) async {
        guard let site = siteUplink, site.translation.runTranslator,
            let ingress = usesTranslationBridge ? NAT64.bridge : hostUplinkBridge
        else { return }
        do {
            let defaults = try await readDefaults(self)
            guard site == siteUplink else { return }
            let links = try NAT64.defaultLinks(defaults, ingress: ingress)
            guard !links.isEmpty else {
                waitForTranslatorRoute()
                return
            }
            if isTranslatorWaitingForRoute || !links.isSubset(of: translatorLinks) {
                // A new route cannot confirm recovery. Reconcile forwarding,
                // firewall and service, including a fresh tunnel probe.
                await apply(self)
                return
            }
        } catch {
            // A failed read is neither a withdrawal nor a recovery.
            guard site == siteUplink, !isTranslatorWaitingForRoute else { return }
            logger.debug("Cannot inspect NAT64 default routes: \(error)")
        }
        await checkLocal(self)
    }

    private func waitForTranslatorRoute() {
        isTranslatorWaitingForRoute = true
        translatorStatus = .failed("Tayga needs an IPv4 default route on a configured uplink")
    }

    private func checkTranslator() async {
        guard await nat64Firewall.isProtected() else {
            translatorStatus = .failed("The NAT64 firewall could not be restored")
            return
        }
        await keepTranslatorGuard()
        guard await !probeTranslator() else { return }
        do { try await restartTranslator() } catch { translatorStatus = .failed(error.localizedDescription) }
    }

    /// A restart of systemd-networkd can remove routing rules that it didn't make.
    private func keepTranslatorGuard() async {
        guard let ingress = usesTranslationBridge ? NAT64.bridge : hostUplinkBridge else { return }
        do {
            let result = try await runProcess("ip", NAT64.addGuard(ingress: ingress))
            guard result.status != 0, !result.output.contains("File exists") else { return }
            logger.error("Cannot restore the routing rule that guards NAT64: \(result.output)")
        } catch {
            logger.error("Cannot restore the routing rule that guards NAT64: \(error)")
        }
    }

    /// Any answer will do: a busy translator can lose one, and a restart cuts
    /// every translated connection.
    private func probeTranslator() async -> Bool {
        (try? await run("ping", ["-6", "-n", "-c", "3", "-i", "0.2", "-W", "1", "-I", NAT64.device, NAT64.probe]))
            != nil
    }

    private func restartTranslator() async throws {
        try await run("systemctl", ["restart", NAT64.unit])
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(300))
            if await probeTranslator() { return }
        }
        throw NetworkError.invalidConfiguration("Tayga does not answer through its tunnel after restart")
    }

    func reconcileTranslator() async {
        if let running = translatorTask { await running.value }
        await runTranslatorTask { await self.applyTranslator() }
    }

    private func runTranslatorTask(_ work: @escaping @Sendable () async -> Void) async {
        let task = Task { await work() }
        translatorTask = task
        await task.value
        // Whoever waited for this one may have started the next already.
        if translatorTask == task { translatorTask = nil }
    }

    private func applyTranslator() async {
        let site = siteUplink
        let lan = site?.uplinkType == .lan && site?.translation.managed == true
        let active = site?.translation.runTranslator == true
        let wasWaiting = isTranslatorWaitingForRoute
        isTranslatorWaitingForRoute = false
        do {
            if !active { try await removeTranslator() }
            if !lan { try await configureTranslationBridge(false) }
            guard let site, lan || active else {
                try await nat64Firewall.remove()
                translatorStatus = .notNeeded
                return
            }
            guard let ingress = lan ? NAT64.bridge : hostUplinkBridge else {
                throw NetworkError.invalidConfiguration("NAT64 needs the site's routed bridge")
            }
            let routing = try await observeRouting(guestDevices: [])
            let (found, hasDefault) = NAT64.egress(routing, ingress: ingress)
            var running: [String] = []
            if active, !hasDefault,
                let unit = try? String(contentsOfFile: Self.unitPath, encoding: .utf8),
                let installed = NAT64.installedLinks(unit: unit, binary: NAT64.binary, ingress: ingress)
            {
                running = installed
            }
            let links = NAT64.links(found, hasDefault: hasDefault, running: running)
            // Protect both host interfaces before adding an address or starting a service.
            try await nat64Firewall.install(
                NAT64.firewall(ingress: ingress, addresses: site.translation.addresses.values, links: links))
            if lan { try await configureTranslationBridge(true) }
            guard active else {
                translatorStatus = .notNeeded
                return
            }
            guard lan || site.hasGatewayCidr6 else {
                throw NetworkError.invalidConfiguration("Routed NAT64 needs an IPv6 gateway")
            }
            if let conflict = NAT64.conflict(routing, pools: site.addressPools.values) {
                throw NetworkError.invalidConfiguration("Tayga's pool \(NAT64.pool) overlaps \(conflict)")
            }
            guard hasDefault else {
                waitForTranslatorRoute()
                guard !running.isEmpty, Self.ownsTranslatorUnit, await probeTranslator() else {
                    throw NetworkError.invalidConfiguration("No IPv4 default route or working Tayga to keep")
                }
                translatorLinks = running
                await keepTranslatorGuard()
                if !wasWaiting { logger.warning("NAT64 has no IPv4 default route; keeping Tayga until it is back") }
                return
            }
            let binary = NAT64.binary
            guard FileManager.default.isExecutableFile(atPath: binary),
                binary.allSatisfy({ $0.isLetter || $0.isNumber || "/._-".contains($0) })
            else { throw NetworkError.invalidConfiguration("Install Tayga with the Strato agent installer") }
            if FileManager.default.fileExists(atPath: Self.unitPath) {
                guard Self.ownsTranslatorUnit else {
                    throw NetworkError.invalidConfiguration("A different service already owns \(Self.unitPath)")
                }
            } else if routing.devices.contains(NAT64.device) {
                throw NetworkError.invalidConfiguration("The device \(NAT64.device) is already in use")
            }
            try FileManager.default.createDirectory(atPath: NAT64.directory, withIntermediateDirectories: true)
            let config = try writeIfChanged(
                NAT64.configuration(cores: ProcessInfo.processInfo.processorCount),
                at: NAT64.directory + "/tayga.conf")
            let unit = try writeIfChanged(
                NAT64.service(binary: binary, ingress: ingress, links: links), at: Self.unitPath)
            if unit { try await run("systemctl", ["daemon-reload"]) }
            if unit
                || !(FileManager.default.fileExists(
                    atPath: "/etc/systemd/system/multi-user.target.wants/" + NAT64.unit))
            {
                try await run("systemctl", ["enable", NAT64.unit])
            }
            if unit || config {
                try await restartTranslator()
            } else if await !probeTranslator() {
                try await restartTranslator()
            }
            translatorLinks = links
            let defaults = try? await readTranslatorDefaults()
            guard site == siteUplink else { return }
            confirmTranslator(defaults: defaults, ingress: ingress)
        } catch {
            // A stale rule set must not leave the translator reachable.
            do { try await removeTranslator() } catch {
                logger.error("Could not withdraw NAT64: \(error)")
            }
            translatorStatus = .failed(error.localizedDescription)
            if !(wasWaiting && isTranslatorWaitingForRoute) { logger.error("Cannot configure NAT64: \(error)") }
        }
    }

    /// The first snapshot predates systemd work and tunnel retries. An
    /// inconclusive second read can preserve health, but cannot establish it.
    func confirmTranslator(defaults: String?, ingress: String) {
        guard let defaults, let current = try? NAT64.defaultLinks(defaults, ingress: ingress) else {
            if translatorStatus != .ready { waitForTranslatorRoute() }
            return
        }
        guard !current.isEmpty, current.isSubset(of: translatorLinks) else {
            waitForTranslatorRoute()
            return
        }
        translatorStatus = .ready
    }

    private func writeIfChanged(_ contents: String, at path: String) throws -> Bool {
        if (try? String(contentsOfFile: path, encoding: .utf8)) == contents { return false }
        try Data(contents.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        return true
    }

    private func removeTranslator() async throws {
        translatorLinks = []
        guard Self.ownsTranslatorUnit else { return }
        try await run("systemctl", ["disable", "--now", NAT64.unit])
        try FileManager.default.removeItem(atPath: Self.unitPath)
        try await run("systemctl", ["daemon-reload"])
        for file in ["tayga.conf", "dynamic.map"] {
            let path = NAT64.directory + "/" + file
            if FileManager.default.fileExists(atPath: path) { try FileManager.default.removeItem(atPath: path) }
        }
    }

    private func configureTranslationBridge(_ needed: Bool) async throws {
        let name = NAT64.bridge
        let marker = "strato-nat64"
        let existing = try await observeBridges().first { $0.name == name }
        let owned = existing?.externalIDs[marker] == "true"
        if !needed && !owned { return }
        let ids = OVNChassisBootstrap.parseExternalIDs(
            try await run("ovs-vsctl", ["get", "Open_vSwitch", ".", "external_ids"]))
        let key = "ovn-bridge-mappings"
        let pair = OVNBridgeMappings.Mapping(physnet: NAT64.physnet, bridge: name)
        let mappings = OVNBridgeMappings.parse(ids[key])
        guard existing == nil || owned,
            !mappings.contains(where: { ($0.bridge == name || $0.physnet == pair.physnet) && $0 != pair })
        else { throw NetworkError.invalidConfiguration("The NAT64 bridge or provider mapping is already in use") }
        var commands: [String] = []
        if needed {
            if !owned {
                commands += [
                    "--", "add-br", name, "--", "set", "bridge", name,
                    "external_ids:\(marker)=true", "other_config:hwaddr=02:64:00:00:00:01",
                ]
            }
        } else {
            commands += ["--", "del-br", name]
        }
        var wanted = mappings.filter { $0 != pair }
        if needed { wanted.append(pair) }
        if Set(wanted) != Set(mappings) {
            commands +=
                wanted.isEmpty
                ? ["--", "remove", "Open_vSwitch", ".", "external_ids", key]
                : ["--", "set", "Open_vSwitch", ".", "external_ids:\(key)=\(OVNBridgeMappings.format(wanted))"]
        }
        if !commands.isEmpty { try await run("ovs-vsctl", ["--timeout=10"] + commands) }
        if needed {
            try await run("ip", ["link", "set", "dev", name, "up"])
            try await run("ip", ["-6", "addr", "replace", NAT64.gateway + "/64", "dev", name, "nodad"])
        }
    }
}
#endif

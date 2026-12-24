import Foundation
import NIOCore
import NIOPosix
import StratoAgentCore

#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct HostUplinkMoveError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Moves the host's card onto the uplink bridge, and back (STR-440).
///
/// `HostUplinkMovePlan` decides what the host gets. This runs it as root, in a
/// systemd unit of its own, so that neither a lost SSH session nor the agent
/// stops it halfway.
struct HostUplinkMover {
    static let moveUnit = "strato-uplink-move"
    static let deadlineUnit = "strato-uplink-deadline"
    static let recoveryUnit = "strato-uplink-recovery.service"
    private static let recoveryUnitPath = "/etc/systemd/system/\(recoveryUnit)"
    /// For each of the three ways to bring the card's setup back.
    private static let restoreSeconds = 20

    var store = HostUplinkMoveStore.standard
    /// Goes to the journal of the unit that this runs in.
    var log: @Sendable (String) -> Void = {
        print($0)
        fflush(nil)
    }

    // MARK: - Commands

    @discardableResult
    private func run(_ command: String, _ arguments: [String], timeout: Duration = .seconds(30)) async throws -> String
    {
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        // systemd gives early boot units a PATH, but not every shell has sbin.
        environment["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        let result: ProcessResult
        do {
            result = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/env"), arguments: [command] + arguments,
                timeout: timeout, environment: environment)
        } catch is ProcessTimedOutError {
            throw HostUplinkMoveError("\(command) \(arguments.joined(separator: " ")) did not finish in time")
        }
        guard result.terminationStatus == 0 else {
            let detail = result.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            throw HostUplinkMoveError("\(command) \(arguments.joined(separator: " ")) failed: \(detail)")
        }
        return String(decoding: result.standardOutput, as: UTF8.self)
    }

    private func succeeds(_ command: String, _ arguments: [String]) async -> Bool {
        (try? await run(command, arguments)) != nil
    }

    private func vsctl(_ arguments: [String]) async throws -> String {
        try await run("ovs-vsctl", ["--timeout=15"] + arguments).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func bootID() throws -> String {
        try String(contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Looking at the host

    /// The card with the host's default route.
    func defaultCard() async throws -> String {
        struct Route: Decodable { let dev: String? }
        var cards: Set<String> = []
        for family in ["-4", "-6"] {
            let output = try await run("ip", ["-j", family, "route", "show", "default"])
            guard output.contains("{") else { continue }
            cards.formUnion(try JSONDecoder().decode([Route].self, from: Data(output.utf8)).compactMap(\.dev))
        }
        guard cards.count == 1, let card = cards.first else {
            throw HostUplinkMoveError(
                cards.isEmpty
                    ? "This host has no default route. Name the card with --interface."
                    : "This host has default routes through \(cards.sorted().joined(separator: ", ")). Name the card "
                        + "with --interface.")
        }
        return card
    }

    func link(_ name: String) async throws -> NetworkdLink {
        guard FileManager.default.fileExists(atPath: "/sys/class/net/\(name)") else {
            throw HostUplinkMoveError("This host has no network device \(name).")
        }
        return try NetworkdLink(
            name: name, statusJSON: await run("networkctl", ["status", name, "--json=short", "--no-pager"]),
            statusText: await run("networkctl", ["status", name, "--no-pager", "--lines=0", "--full"]),
            addressJSON: await run("ip", ["-j", "addr", "show", "dev", name]),
            routeJSON: [
                await run("ip", ["-j", "-4", "route", "show", "table", "all", "dev", name]),
                await run("ip", ["-j", "-6", "route", "show", "table", "all", "dev", name]),
            ])
    }

    func observe(card name: String, bridge: String) async throws -> HostUplinkMoveObservation {
        guard await succeeds("systemctl", ["is-active", "systemd-networkd.service"]) else {
            throw HostUplinkMoveError(
                "systemd-networkd is not running. Hosts that use another network manager are not supported.")
        }
        let card = try await link(name)
        let files = [card.networkFile].compactMap { $0 } + card.dropIns
        let bridges = try await vsctl(["list-br"]).split(separator: "\n").map(String.init)
        var current: String?
        for candidate in bridges where current == nil {
            let ports = try await vsctl(["list-ifaces", candidate]).split(separator: "\n")
            if ports.contains(Substring(name)) { current = candidate }
        }
        var networkFiles: Set<String> = []
        for directory in ["/etc", "/run", "/usr/local/lib", "/usr/lib"] {
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: "\(directory)/systemd/network")) ?? []
            networkFiles.formUnion(entries.filter { $0.hasSuffix(".network") })
        }
        var startsAtBoot = false
        for unit in ["openvswitch-switch.service", "openvswitch.service"] where !startsAtBoot {
            startsAtBoot = await succeeds("systemctl", ["is-enabled", unit])
        }
        var waitOnlineFiles: [String] = []
        for property in ["FragmentPath", "DropInPaths"] {
            let paths = try await run(
                "systemctl", ["show", "--value", "--property=\(property)", "systemd-networkd-wait-online.service"])
            waitOnlineFiles += paths.split(whereSeparator: \.isWhitespace).map(String.init)
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: "/sys/class/net/\(name)")
        return HostUplinkMoveObservation(
            card: card, configuration: try files.map { try String(contentsOfFile: $0, encoding: .utf8) },
            bridge: bridges.contains(bridge) ? try await observeBridge(bridge) : nil, currentBridge: current,
            cardUsers: entries.filter { $0.hasPrefix("upper_") || $0.hasPrefix("master") }
                .map { $0.hasPrefix("upper_") ? String($0.dropFirst(6)) : "another device" }.sorted(),
            networkFiles: networkFiles, switchStartsAtBoot: startsAtBoot,
            waitOnlineUnit: try waitOnlineFiles.map { try String(contentsOfFile: $0, encoding: .utf8) })
    }

    private func observeBridge(_ name: String) async throws -> HostUplinkMoveObservation.Bridge {
        var ports: [String: String] = [:]
        for port in try await vsctl(["list-ifaces", name]).split(separator: "\n").map(String.init) {
            ports[port] = try await vsctl(["get", "interface", port, "type"]).replacingOccurrences(of: "\"", with: "")
        }
        let address = try await vsctl(["--if-exists", "get", "bridge", name, "other-config:hwaddr"])
            .replacingOccurrences(of: "\"", with: "")
        // OVS keeps the device out of the kernel until ovs-vswitchd has made it.
        let addresses = try? await link(name).addressing.addresses
        return .init(
            hasController: try await !vsctl(["get-controller", name]).isEmpty,
            isFailSecure: try await vsctl(["get-fail-mode", name]) == "secure",
            hardwareAddress: address.isEmpty ? nil : address, ports: ports, addresses: (addresses ?? []).sorted())
    }

    /// Settings that name the card and don't follow the addresses.
    func warnings(about card: String) async -> [String] {
        var found: [String] = []
        if let rules = try? await run("nft", ["list", "ruleset"]), rules.contains("\"\(card)\"") {
            found.append("Firewall rules name \(card)")
        }
        if let rules = try? await run("ip", ["-j", "rule", "show"]), rules.contains("\"\(card)\"") {
            found.append("Routing policy rules name \(card)")
        }
        return found
    }

    // MARK: - Checking

    /// Nil when `device` carries what the host had, and the gateway and the
    /// control plane answer.
    private func problem(on device: String, _ record: HostUplinkMoveRecord, checksControlPlane: Bool = true) async
        -> String?
    {
        do {
            let current = try await link(device).addressing
            let other = device == record.card ? record.bridge : record.card
            if let left = try await leftover(on: other, record) { return left }
            if let missing = record.addressing.missing(from: current) { return "\(device) lacks \(missing)" }
            for gateway in record.addressing.gateways.sorted() {
                guard try await answers(gateway, on: device) else { return "The gateway \(gateway) does not answer" }
            }
            guard checksControlPlane, let host = record.controlPlaneHost, let port = record.controlPlanePort else {
                return nil
            }
            try await connect(host: host, port: port)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// A default route that stayed on the device that the host left would take part
    /// of the traffic. Nil without one, also when the device is gone.
    private func leftover(on device: String, _ record: HostUplinkMoveRecord) async throws -> String? {
        guard FileManager.default.fileExists(atPath: "/sys/class/net/\(device)") else { return nil }
        let current = try await link(device).addressing
        let routes = current.routes.intersection(record.addressing.routes).map(\.description).sorted()
        guard !routes.isEmpty else { return nil }
        await clear(device, record)
        return "\(device) still has the route \(routes.joined(separator: ", "))"
    }

    /// Only the neighbor lookup counts: many routers don't answer pings.
    private func answers(_ gateway: String, on device: String) async throws -> Bool {
        struct Neighbor: Decodable {
            let lladdr: String?
            let state: [String]
        }
        Self.poke(gateway.hasPrefix("fe80:") ? "\(gateway)%\(device)" : gateway)
        try await Task.sleep(for: .milliseconds(300))
        let output = try await run("ip", ["-j", "neigh", "show", "to", gateway, "dev", device])
        guard output.contains("{") else { return false }
        return try JSONDecoder().decode([Neighbor].self, from: Data(output.utf8)).contains {
            $0.lladdr != nil && Set($0.state).isDisjoint(with: ["FAILED", "INCOMPLETE"])
        }
    }

    /// Sends one datagram, so that the kernel looks up the neighbor.
    private static func poke(_ address: String) {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        #if canImport(Glibc)
        hints.ai_socktype = CInt(SOCK_DGRAM.rawValue)
        #else
        hints.ai_socktype = SOCK_DGRAM
        #endif
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, "9", &hints, &result) == 0, let info = result?.pointee else { return }
        defer { freeaddrinfo(result) }
        let descriptor = socket(info.ai_family, info.ai_socktype, 0)
        guard descriptor >= 0 else { return }
        defer { _ = close(descriptor) }
        _ = sendto(descriptor, "", 0, 0, info.ai_addr, info.ai_addrlen)
    }

    func connect(host: String, port: Int) async throws {
        do {
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connectTimeout(.seconds(5)).connect(host: host, port: port).get()
            try? await channel.close()
        } catch {
            throw HostUplinkMoveError("Can't connect to the control plane at \(host), port \(port): \(error)")
        }
    }

    /// Nil once there is no problem, or the last one when time runs out.
    private func lastProblem(within seconds: Int, _ check: () async -> String?) async -> String? {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while true {
            guard let problem = await check() else { return nil }
            guard ContinuousClock.now < deadline else { return problem }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    // MARK: - Starting a move

    /// Saves the move, arms the undo, and only then starts it in the background.
    func start(_ record: HostUplinkMoveRecord, plan: HostUplinkMovePlan) async throws {
        guard let lock = try await waitForLock() else {
            throw HostUplinkMoveError("The agent or another command is changing the uplink bridge. Try again.")
        }
        do {
            defer { withExtendedLifetime(lock) {} }
            if let old = try store.load(), old.phase != .undone {
                throw HostUplinkMoveError("Another move is already there. See host-uplink status.")
            }
            try store.save(record)
        }
        do {
            try await armRecovery()
            // For a worker that hangs. systemd undoes the move of one that dies.
            let limit = record.checkSeconds + record.confirmSeconds + 3 * Self.restoreSeconds + 60
            try await run(
                "systemd-run",
                [
                    "--quiet", "--collect", "--unit=\(Self.deadlineUnit)", "--on-active=\(limit)s",
                    "--timer-property=AccuracySec=1s", "systemctl", "start", Self.recoveryUnit,
                ])
            try await run(
                "systemd-run",
                [
                    "--quiet", "--collect", "--unit=\(Self.moveUnit)", "--property=OnFailure=\(Self.recoveryUnit)",
                    "--property=TimeoutStopSec=5",
                    try Self.executable(), "host-uplink", "run-move",
                ])
        } catch {
            var record = record
            record.phase = .undone
            record.problem = "The move did not start: \(error.localizedDescription)"
            try store.save(record)
            await disarmRecovery()
            throw error
        }
    }

    static func executable() throws -> String {
        guard let path = Bundle.main.executablePath else {
            throw HostUplinkMoveError("Can't find the path of this program.")
        }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// The unit that undoes an unfinished move. At boot it runs before the
    /// network and Open vSwitch start, so the host comes up as it was.
    private func armRecovery() async throws {
        let executable = try Self.executable()
        let unit = """
            # Written by "strato-agent host-uplink move", and removed once it is confirmed.
            [Unit]
            Description=Undo an unfinished move of this host's network card
            DefaultDependencies=no
            RequiresMountsFor=/etc/strato \(executable)
            After=local-fs.target ovsdb-server.service
            Before=ovs-vswitchd.service systemd-networkd.service network.target

            [Service]
            Type=oneshot
            ExecStart=\(executable) host-uplink recover
            TimeoutStartSec=300

            [Install]
            WantedBy=multi-user.target

            """
        try HostUplinkMoveFiles.write(unit, to: Self.recoveryUnitPath, like: nil)
        try await run("systemctl", ["daemon-reload"])
        try await run("systemctl", ["enable", "--quiet", Self.recoveryUnit])
        // On disk before the network changes, whatever happens to the power.
        sync()
    }

    private func disarmRecovery() async {
        _ = await succeeds("systemctl", ["stop", "\(Self.deadlineUnit).timer"])
        _ = await succeeds("systemctl", ["disable", "--quiet", Self.recoveryUnit])
        try? HostUplinkMoveFiles.remove(Self.recoveryUnitPath)
        _ = await succeeds("systemctl", ["daemon-reload"])
    }

    // MARK: - Moving

    /// The whole move, from the unit that `start` launched.
    func runMove() async throws {
        guard let lock = try await waitForLock() else {
            throw HostUplinkMoveError("Another process is changing the uplink bridge.")
        }
        defer { withExtendedLifetime(lock) {} }
        guard var record = try store.load(), record.phase == .prepared else {
            throw HostUplinkMoveError("There is no move to run.")
        }
        do {
            let observation = try await observe(card: record.card, bridge: record.bridge)
            let plan = try HostUplinkMovePlan(observation, bridge: record.bridge)
            guard plan.addressing == record.addressing, plan.sourceDigest == record.sourceDigest,
                plan.createsBridge == record.createdBridge
            else { throw HostUplinkMoveError("The host's network changed since the command looked at it.") }
            try enter(.moving, &record)
            try await move(plan, record: record, source: observation.card.networkFile)
        } catch {
            try await undo(&record, because: error.localizedDescription)
            return
        }

        if let problem = await lastProblem(within: record.checkSeconds, { await problem(on: record.bridge, record) }) {
            try await undo(&record, because: problem)
            return
        }
        if record.needsConfirmation {
            try enter(.awaitingConfirmation, &record)
            let deadline = ContinuousClock.now + .seconds(record.confirmSeconds)
            while !store.isConfirmed(record) {
                guard ContinuousClock.now < deadline else {
                    try await undo(&record, because: "Nobody confirmed the move in time.")
                    return
                }
                try await Task.sleep(for: .milliseconds(300))
            }
        }
        // ovs-vsctl returns before its change is on disk. A power cut could otherwise
        // leave the host with the files of the move, but without the bridge.
        sync()
        try enter(.confirmed, &record)
        await disarmRecovery()
    }

    /// Take the host's addresses and routes off the device that it leaves. networkd
    /// forgets routes that it added before it was restarted, when the host has FRR
    /// (`ManageForeignRoutes=no`). Traffic would go on using them.
    private func clear(_ device: String, _ record: HostUplinkMoveRecord) async {
        _ = await succeeds("ip", ["addr", "flush", "dev", device])
        for table in Set(record.addressing.routes.map(\.table)).union(["main"]).sorted() {
            for family in ["-4", "-6"] {
                _ = await succeeds("ip", [family, "route", "flush", "dev", device, "table", table])
            }
        }
    }

    private func waitForLock() async throws -> HostUplinkLock? {
        for _ in 0..<100 {
            if let lock = try store.lock() { return lock }
            try await Task.sleep(for: .milliseconds(200))
        }
        return nil
    }

    private func enter(_ phase: HostUplinkMoveRecord.Phase, _ record: inout HostUplinkMoveRecord) throws {
        record.phase = phase
        try store.save(record)
        log("Host uplink move: \(phase.rawValue)")
    }

    private func move(_ plan: HostUplinkMovePlan, record: HostUplinkMoveRecord, source: String?) async throws {
        for file in plan.files {
            let isForNetworkd = file.path.hasPrefix(HostUplinkMovePlan.directory)
            try HostUplinkMoveFiles.write(file.contents, to: file.path, like: isForNetworkd ? source : nil)
        }
        // The host is off the network from here until networkd has read the files.
        _ = try await vsctl(plan.attachArguments(moveID: record.id))
        await clear(record.card, record)
        try await run("networkctl", ["reload"])
    }

    // MARK: - Undoing

    /// Undoes a confirmed move, in the background like the move itself.
    func startUndo() async throws {
        guard let lock = try await waitForLock() else {
            throw HostUplinkMoveError("The agent or another command is changing the uplink bridge. Try again.")
        }
        do {
            defer { withExtendedLifetime(lock) {} }
            guard var record = try store.load(), record.phase != .undone else {
                throw HostUplinkMoveError("This host's card was not moved, so there is nothing to undo.")
            }
            try await armRecovery()
            record.phase = .undoing
            record.problem = nil
            try store.save(record)
        }
        try await run("systemctl", ["start", "--no-block", Self.recoveryUnit])
    }

    /// Undoes whatever is unfinished. Runs at boot, when the move's own process
    /// died, and when it ran out of time.
    func recover() async throws {
        guard let saved = try store.load(), saved.isUnresolved else {
            await disarmRecovery()
            return
        }
        // It may hang while it holds the lock.
        _ = await succeeds("systemctl", ["stop", "\(Self.moveUnit).service"])
        guard let lock = try await waitForLock() else {
            throw HostUplinkMoveError("Another process is changing the uplink bridge.")
        }
        defer { withExtendedLifetime(lock) {} }
        // It may also have finished in the meantime.
        guard var record = try store.load(), record.isUnresolved else { return }
        let reason: String?
        switch record.phase {
        case .undoing, .undoFailed: reason = record.problem
        case .prepared, .moving, .awaitingConfirmation, .confirmed, .undone:
            reason =
                try record.bootID == Self.bootID()
                ? "The process that ran the move stopped." : "The host restarted before the move was confirmed."
        }
        try await undo(&record, because: reason)
    }

    private func undo(_ record: inout HostUplinkMoveRecord, because reason: String?) async throws {
        let reason = reason.map { $0.hasSuffix(".") ? $0 : "\($0)." }
        record.problem = reason
        try enter(.undoing, &record)
        if let reason { log("Undoing the move: \(reason)") }
        for path in HostUplinkMovePlan.filePaths(card: record.card, bridge: record.bridge) {
            try HostUplinkMoveFiles.remove(path)
        }
        let networkIsUp = await succeeds("systemctl", ["is-active", "systemd-networkd.service"])
        var leftover: String?
        do {
            try await detach(record, waits: networkIsUp)
        } catch {
            log(error.localizedDescription)
            // Only the database is needed to take the card out. With a hung
            // ovs-vswitchd, the first try has done it already.
            _ = await succeeds("systemctl", ["start", "ovsdb-server.service"])
            do { try await detach(record, waits: false) } catch { leftover = error.localizedDescription }
        }
        sync()
        // At boot, networkd starts after this and reads the original files.
        guard networkIsUp else {
            try await finishUndo(&record, leftover: leftover)
            return
        }

        var problem = await restored(record, "networkctl reload") {
            try await restoreWithNetworkd(record, restarts: false)
        }
        if problem != nil {
            problem = await restored(record, "restarting systemd-networkd") {
                try await restoreWithNetworkd(record, restarts: true)
            }
        }
        if let cause = problem {
            let rest = await restored(record, "adding the addresses by hand") { try await restoreByHand(record) }
            record.problem = [
                reason, "systemd-networkd did not bring the card's setup back: \(cause).",
                rest.map { "Adding the addresses by hand was not enough either: \($0)." }
                    ?? "They were added by hand, and won't be renewed.",
                "Run strato-agent host-uplink undo to try again.",
            ].compactMap { $0 }.joined(separator: " ")
            // The unit stays, so that a restart tries again too.
            try enter(.undoFailed, &record)
            return
        }
        try await finishUndo(&record, leftover: leftover)
    }

    /// `leftover` is why Open vSwitch still lists the card. It would take the card
    /// away from the host again once it runs.
    private func finishUndo(_ record: inout HostUplinkMoveRecord, leftover: String?) async throws {
        guard let leftover else {
            try enter(.undone, &record)
            await disarmRecovery()
            return
        }
        record.problem = [
            record.problem, "\(record.card) is still a port of \(record.bridge) in Open vSwitch: \(leftover).",
            "Run strato-agent host-uplink undo to try again.",
        ].compactMap { $0 }.joined(separator: " ")
        try enter(.undoFailed, &record)
    }

    /// Nil once the card has everything back.
    private func restored(
        _ record: HostUplinkMoveRecord, _ name: String, by step: () async throws -> Void
    ) async -> String? {
        log("Restoring the card: \(name)")
        do {
            try await step()
        } catch {
            log(error.localizedDescription)
        }
        return await lastProblem(within: Self.restoreSeconds) {
            await problem(on: record.card, record, checksControlPlane: false)
        }
    }

    private func detach(_ record: HostUplinkMoveRecord, waits: Bool) async throws {
        let options = waits ? [] : ["--no-wait"]
        guard try await vsctl(options + ["list-br"]).split(separator: "\n").contains(Substring(record.bridge)) else {
            return
        }
        // OVN's own patch ports come back by themselves. A mapping means that the
        // agent or an operator uses the bridge by now.
        let mappings = try await vsctl(
            options + ["--if-exists", "get", "open_vswitch", ".", "external_ids:ovn-bridge-mappings"])
        let isMapped = OVNBridgeMappings.parse(mappings.replacingOccurrences(of: "\"", with: ""))
            .contains { $0.bridge == record.bridge }
        var others: [String] = []
        for port in try await vsctl(options + ["list-ports", record.bridge]).split(separator: "\n").map(String.init)
        where port != record.card {
            others.append(port)
        }
        _ = try await vsctl(options + record.detachArguments(bridgeIsUnused: !isMapped && others.isEmpty))
    }

    private func restoreWithNetworkd(_ record: HostUplinkMoveRecord, restarts: Bool) async throws {
        if restarts {
            // An ovs-vswitchd that hangs never lets go of the card.
            _ = await succeeds("ovs-dpctl", ["del-if", "ovs-system", record.card])
            // The recovery unit is ordered before networkd for boot. A normal restart
            // from inside it would wait for that unit to end.
            try await run(
                "systemctl", ["--job-mode=ignore-dependencies", "restart", "systemd-networkd.service"])
        } else {
            try await run("networkctl", ["reload"])
        }
        // A bridge that stays would answer for the host's addresses too.
        await clear(record.bridge, record)
        try await run("networkctl", ["reconfigure", record.card])
    }

    /// The last resort: better a host with addresses that don't renew than one
    /// that nobody can reach.
    private func restoreByHand(_ record: HostUplinkMoveRecord) async throws {
        try await run("ip", ["link", "set", "dev", record.card, "up"])
        for address in record.addressing.addresses.sorted() {
            try await run("ip", ["addr", "replace", address, "dev", record.card])
        }
        // Gateways after the routes that lead to them.
        for route in record.addressing.routes.sorted(by: { ($0.gateway == nil ? 0 : 1) < ($1.gateway == nil ? 0 : 1) })
        {
            let family = (route.gateway ?? route.destination).contains(":") ? "-6" : "-4"
            let hop = route.gateway.map { ["via", $0] } ?? []
            _ = await succeeds(
                "ip",
                [family, "route", "replace", route.destination] + hop + ["dev", record.card, "table", route.table])
        }
        if !record.addressing.dnsServers.isEmpty {
            _ = await succeeds("resolvectl", ["dns", record.card] + record.addressing.dnsServers.sorted())
        }
    }
}

/// Files that systemd reads.
enum HostUplinkMoveFiles {
    /// Written in one step and flushed to disk. Gets the owner and mode of `source`,
    /// because networkd doesn't run as root and such files can hold secrets.
    static func write(_ contents: String, to path: String, like source: String?) throws {
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let temporary = "\(directory)/.\((path as NSString).lastPathComponent).new"
        _ = unlink(temporary)
        let file = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw failure("create", temporary) }
        defer { _ = close(file) }
        try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: Data(contents.utf8))
        var mode: mode_t = 0o644
        if let source {
            var info = stat()
            guard stat(source, &info) == 0 else { throw failure("inspect", source) }
            guard fchown(file, info.st_uid, info.st_gid) == 0 else { throw failure("set the owner of", temporary) }
            mode = info.st_mode & 0o777
        }
        guard fchmod(file, mode) == 0, fsync(file) == 0, rename(temporary, path) == 0 else {
            throw failure("write", path)
        }
        try flush(directory)
    }

    static func remove(_ path: String) throws {
        guard unlink(path) == 0 else {
            if errno == ENOENT { return }
            throw failure("remove", path)
        }
        try flush((path as NSString).deletingLastPathComponent)
    }

    private static func flush(_ directory: String) throws {
        let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure("open", directory) }
        defer { _ = close(descriptor) }
        guard fsync(descriptor) == 0 else { throw failure("flush", directory) }
    }

    private static func failure(_ action: String, _ path: String) -> HostUplinkMoveError {
        HostUplinkMoveError("Could not \(action) \(path): \(String(cString: strerror(errno)))")
    }
}

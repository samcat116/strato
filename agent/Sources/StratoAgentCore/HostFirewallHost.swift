import Foundation

#if canImport(Glibc)
import Glibc
#endif

/// Runs `nft` and `systemctl` on this host.
public struct HostFirewallHost: HostFirewallHosting {
    private let table: HostFirewallTable
    private let executor: any NodeDependencyCommandExecuting
    private let scriptPath: String
    private let unitDirectory: String
    /// Only there when systemd runs the host. A container has no units to add.
    private let systemdMarker: String

    public init(
        _ table: HostFirewallTable,
        executor: any NodeDependencyCommandExecuting = NodeDependencyCommandExecutor(),
        unitDirectory: String = "/etc/systemd/system", systemdMarker: String = "/run/systemd/system"
    ) {
        self.executor = executor
        self.table = table
        self.scriptPath = table.scriptPath
        self.unitDirectory = unitDirectory
        self.systemdMarker = systemdMarker
    }

    // MARK: - Rules

    public func protectionFailed() async throws {
        guard table == .nat64, NAT64.ownsUnit(at: unitDirectory + "/" + NAT64.unit) else { return }
        try await systemctl(["stop", NAT64.unit])
    }

    public func protectionRestored() async throws {
        guard table == .nat64, NAT64.ownsUnit(at: unitDirectory + "/" + NAT64.unit) else { return }
        // Its start loads the rules too, and must not wait for this.
        try await systemctl(["start", "--no-block", NAT64.unit])
    }

    public func load() async throws {
        try await check(run(try nft(), ["-f", scriptPath]))
    }

    public func unload() async throws {
        // Adding it first makes this work when the table is already gone.
        let table = "table inet \(self.table.name)"
        try await check(run(try nft(), ["add \(table); delete \(table)"]))
    }

    public func listing() async throws -> String? {
        // `-s` leaves the counters out.
        let result = try await run(try nft(), ["-s", "list", "table", "inet", table.name])
        return result.terminationStatus == 0 ? String(decoding: result.standardOutput, as: UTF8.self) : nil
    }

    // MARK: - Saved copy

    public func savedScript() throws -> String? {
        guard FileManager.default.fileExists(atPath: scriptPath) else { return nil }
        return try String(contentsOfFile: scriptPath, encoding: .utf8)
    }

    public func save(_ script: String) async throws {
        if try savedScript() != script { try DurableFileWriter().write(Data(script.utf8), to: scriptPath) }
        guard FileManager.default.fileExists(atPath: systemdMarker) else { return }
        let path = "\(unitDirectory)/\(table.unit)"
        let text = Self.unitFile(nft: try nft(), scriptPath: scriptPath)
        if (try? String(contentsOfFile: path, encoding: .utf8)) != text {
            try DurableFileWriter().write(Data(text.utf8), to: path, permissions: 0o644)
            try await systemctl(["daemon-reload"])
        }
        if !FileManager.default.fileExists(atPath: "\(unitDirectory)/\(Self.target).wants/\(table.unit)") {
            // Started as well, because systemd only passes on a reload of
            // nftables.service to a unit that is active.
            try await systemctl(["enable", "--now", table.unit])
        }
    }

    public func removeSaved() async throws {
        let path = "\(unitDirectory)/\(table.unit)"
        if FileManager.default.fileExists(atPath: path) {
            try await systemctl(["disable", "--now", table.unit])
            try FileManager.default.removeItem(atPath: path)
            try await systemctl(["daemon-reload"])
        }
        if FileManager.default.fileExists(atPath: scriptPath) {
            try FileManager.default.removeItem(atPath: scriptPath)
        }
    }

    private static let target = "sysinit.target"

    /// Loads the rules before the host has a network, and again after a restart
    /// or reload of `nftables.service`, which clears every table.
    static func unitFile(nft: String, scriptPath: String) -> String {
        """
        # Written by strato-agent, which overwrites changes made here.
        [Unit]
        Description=Keep Strato VMs away from this host's services
        DefaultDependencies=no
        RequiresMountsFor=\(scriptPath)
        ConditionPathExists=\(scriptPath)
        Wants=network-pre.target
        Before=network-pre.target shutdown.target
        Conflicts=shutdown.target
        After=nftables.service
        PartOf=nftables.service
        ReloadPropagatedFrom=nftables.service

        [Service]
        Type=oneshot
        RemainAfterExit=yes
        ExecStart=\(nft) -f \(scriptPath)
        ExecReload=\(nft) -f \(scriptPath)

        [Install]
        WantedBy=\(target)

        """
    }

    // MARK: - Tools

    private func nft() throws -> String { try Self.tool("nft", package: "nftables") }

    private static func tool(_ name: String, package: String) throws -> String {
        let candidates = ["/usr/sbin", "/usr/bin", "/sbin", "/bin"].map { "\($0)/\(name)" }
        guard let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw HostFirewallError.unavailable(
                "This host has no \(name) command, which it needs to keep VMs away from its services. Install "
                    + "\(package)")
        }
        return path
    }

    private func systemctl(_ arguments: [String]) async throws {
        try await check(run(try Self.tool("systemctl", package: "systemd"), arguments))
    }

    private func run(_ executable: String, _ arguments: [String]) async throws -> ProcessResult {
        try await executor.execute(
            BoundedHostCommand(
                executable: executable, arguments: arguments, timeout: .seconds(15), outputLimitBytes: 1 << 20))
    }

    private func check(_ result: ProcessResult) throws {
        guard result.terminationStatus == 0 else {
            throw HostFirewallError.commandFailed(
                result.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    // MARK: - Changes

    #if os(Linux)
    /// The kernel tells every netlink socket in this group about changes to
    /// nftables, whoever makes them. That includes `iptables`, which uses
    /// nftables underneath.
    public func changes() throws -> AsyncStream<Void> {
        let netfilter: Int32 = 12  // NETLINK_NETFILTER
        let group: UInt32 = 1 << (7 - 1)  // NFNLGRP_NFTABLES
        let socket = Glibc.socket(
            AF_NETLINK, Int32(SOCK_RAW.rawValue) | Int32(SOCK_CLOEXEC.rawValue) | Int32(SOCK_NONBLOCK.rawValue),
            netfilter)
        guard socket >= 0 else { throw Self.watchError() }
        // struct sockaddr_nl, which Glibc doesn't export to Swift.
        let address: (family: UInt16, pad: UInt16, pid: UInt32, groups: UInt32) = (UInt16(AF_NETLINK), 0, 0, group)
        let bound = withUnsafeBytes(of: address) { bytes in
            bind(socket, bytes.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(bytes.count))
        }
        guard bound == 0 else {
            let error = Self.watchError()
            close(socket)
            throw error
        }

        // One waiting element is enough: the reader looks at the current rules.
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeReadSource(
            fileDescriptor: socket, queue: DispatchQueue(label: "strato.host-firewall"))
        source.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let count = recv(socket, &buffer, buffer.count, 0)
                if count > 0 { continue }
                // ENOBUFS means that some were lost, which is a change as well.
                if count < 0, errno == EINTR || errno == ENOBUFS { continue }
                if count < 0, errno == EAGAIN { break }
                continuation.finish()
                return
            }
            continuation.yield()
        }
        source.setCancelHandler { close(socket) }
        nonisolated(unsafe) let cancellable = source  // Dispatch sources are thread-safe.
        continuation.onTermination = { _ in cancellable.cancel() }
        source.resume()
        return stream
    }

    private static func watchError() -> HostFirewallError {
        .unavailable("Could not watch this host's firewall for changes: \(String(cString: strerror(errno)))")
    }
    #else
    public func changes() throws -> AsyncStream<Void> {
        throw HostFirewallError.unavailable("This host has no nftables")
    }
    #endif
}

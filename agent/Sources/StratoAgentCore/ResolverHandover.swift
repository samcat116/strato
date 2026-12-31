import Foundation
import Logging

/// The time that a CoreDNS may go on without an agent (#1963).
///
/// An agent that stops leaves CoreDNS running, so that VMs can look up names
/// until the next one takes over. The next one may never come, and nobody would
/// tell CoreDNS about changed names then. So the agent that stops writes down a
/// deadline, and starts a process that ends CoreDNS when it has passed.
///
/// An agent takes over by writing the Corefile, which every agent does at its
/// first sync, also one from before this existed.
public struct ResolverHandover: Codable, Sendable, Equatable {
    /// Longer than an update that fails and goes back to the previous agent.
    public static let limit: TimeInterval = 30 * 60

    /// Only the process that was started for the latest handover ends CoreDNS.
    public let token: UUID
    /// In seconds since the host booted.
    let deadline: TimeInterval
    let configuration: Stamp
    /// What runs, in case the next agent would start another CoreDNS.
    public let program: Program

    public struct Program: Codable, Sendable, Equatable {
        /// As in the process's arguments.
        public let path: String
        /// The file behind it, without links. For a process, as the kernel names
        /// it: with " (deleted)" once another file has taken its place.
        public let executable: String

        public init(path: String, executable: String) {
            self.path = path
            self.executable = executable
        }
    }

    /// Tells one written Corefile from the next, also with the same content.
    struct Stamp: Codable, Sendable, Equatable {
        let file: UInt64
        let modified: TimeInterval

        init?(layout: ResolverDirectoryLayout) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: layout.corefilePath),
                let file = attributes[.systemFileNumber] as? NSNumber,
                let modified = attributes[.modificationDate] as? Date
            else { return nil }
            self.file = file.uint64Value
            self.modified = modified.timeIntervalSince1970
        }
    }

    public static func load(root: String) -> ResolverHandover? {
        let path = ResolverDirectoryLayout(root: root).handoverFilePath
        return FileManager.default.contents(atPath: path)
            .flatMap { try? JSONDecoder().decode(ResolverHandover.self, from: $0) }
    }

    /// Writes down that CoreDNS is on its own from now on. A deadline that no
    /// agent has answered yet stays, or agents that keep failing would move it
    /// forever.
    public static func begin(
        root: String, program: Program, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) throws -> ResolverHandover {
        let layout = ResolverDirectoryLayout(root: root)
        guard let stamp = Stamp(layout: layout) else { throw ResolverHandoverError.noConfiguration }
        var deadline = uptime + limit
        if let earlier = load(root: root), earlier.isOpen(root: root) { deadline = min(deadline, earlier.deadline) }
        let handover = ResolverHandover(
            token: UUID(), deadline: deadline, configuration: stamp, program: program)
        try JSONEncoder().encode(handover).write(to: URL(fileURLWithPath: layout.handoverFilePath), options: .atomic)
        return handover
    }

    /// Whether no agent has taken over yet.
    func isOpen(root: String) -> Bool { Stamp(layout: ResolverDirectoryLayout(root: root)) == configuration }

    /// Takes over without a sync, by touching the Corefile. CoreDNS compares
    /// its content, so it doesn't load it again.
    public static func claim(root: String) throws {
        guard let handover = load(root: root), handover.isOpen(root: root) else { return }
        try FileManager.default.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: ResolverDirectoryLayout(root: root).corefilePath)
    }
}

public enum ResolverHandoverError: Error, LocalizedError {
    case noConfiguration
    case notRecorded

    public var errorDescription: String? {
        switch self {
        case .noConfiguration: "the resolver has no configuration"
        case .notRecorded: "the next agent wouldn't find the running resolver"
        }
    }
}

/// What the process that `ResolverHandover` speaks of does.
public struct ResolverExpiry: Sendable {
    let root: String
    let token: UUID
    let host: any ResolverHosting
    let logger: Logger
    var uptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }

    public init(root: String, token: UUID, host: any ResolverHosting, logger: Logger) {
        self.root = root
        self.token = token
        self.host = host
        self.logger = logger
    }

    /// Returns when an agent has taken over, or CoreDNS is gone.
    public func run() async {
        while let handover = ResolverHandover.load(root: root), handover.token == token,
            handover.isOpen(root: root), let resolver = host.adoptable(root: root)
        {
            let remaining = handover.deadline - uptime()
            guard remaining > 0 else {
                logger.warning(
                    "No agent took over the host resolver in time; stopping it, so that it doesn't answer with old names",
                    metadata: ["pid": .stringConvertible(resolver.pid)])
                // Its files stay: an agent that starts right now may be writing them.
                await host.terminate(pid: resolver.pid, root: root)
                return
            }
            await sleep(min(remaining, 5))
        }
    }
}

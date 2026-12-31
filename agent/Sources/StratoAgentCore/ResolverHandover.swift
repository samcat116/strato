import Foundation
import Logging
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Which CoreDNS was started. Written down at the start, because the next agent
/// may be configured with another one, and a link may lead elsewhere by then.
public struct ResolverProgram: Codable, Sendable, Equatable {
    /// As in the process's arguments.
    public let path: String
    /// The file behind it, without links.
    public let executable: String

    public init(path: String) {
        self.path = path
        executable = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    public static func load(root: String) -> ResolverProgram? {
        FileManager.default.contents(atPath: ResolverDirectoryLayout(root: root).programFilePath)
            .flatMap { try? JSONDecoder().decode(ResolverProgram.self, from: $0) }
    }

    public func write(root: String) throws {
        try JSONEncoder().encode(self)
            .write(to: URL(fileURLWithPath: ResolverDirectoryLayout(root: root).programFilePath), options: .atomic)
    }
}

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

    /// Writes down that CoreDNS is on its own from now on, until `latest` if that
    /// is sooner. A deadline that no agent has answered yet stays, or agents that
    /// keep failing would move it forever.
    public static func begin(
        root: String, latest: TimeInterval? = nil, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) throws -> ResolverHandover {
        let layout = ResolverDirectoryLayout(root: root)
        guard let stamp = Stamp(layout: layout) else { throw ResolverHandoverError.noConfiguration }
        var deadline = min(uptime + limit, latest ?? .infinity)
        if let earlier = load(root: root), earlier.isOpen(root: root) { deadline = min(deadline, earlier.deadline) }
        let handover = ResolverHandover(
            token: UUID(), deadline: deadline, configuration: stamp)
        try JSONEncoder().encode(handover).write(to: URL(fileURLWithPath: layout.handoverFilePath), options: .atomic)
        return handover
    }

    /// Whether no agent has taken over yet.
    func isOpen(root: String) -> Bool { Stamp(layout: ResolverDirectoryLayout(root: root)) == configuration }

    /// Takes over, by touching the Corefile. CoreDNS compares its content, so it
    /// doesn't load it again. Returns the deadline that this answered.
    ///
    /// Once this returns, the process that waits for the deadline doesn't touch
    /// CoreDNS any more, or has stopped it already.
    @discardableResult
    public static func claim(root: String) async throws -> TimeInterval? {
        guard let handover = load(root: root), handover.isOpen(root: root) else { return nil }
        return try await exclusively(root: root) {
            // Not one that began while this waited: its agent has stopped.
            guard load(root: root)?.token == handover.token, handover.isOpen(root: root) else { return nil }
            try FileManager.default.setAttributes(
                [.modificationDate: Date()], ofItemAtPath: ResolverDirectoryLayout(root: root).corefilePath)
            return handover.deadline
        }
    }

    /// Keeps a takeover, a new handover and the end of an old one apart. Longer
    /// than it takes to stop a CoreDNS that ignores the first signal.
    public static func exclusively<Result: Sendable>(
        root: String, timeout: Duration = .seconds(5), _ body: () async throws -> Result
    ) async throws -> Result {
        let file = open(root + "/handover.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw ResolverHandoverError.notLocked(errno) }
        defer { _ = close(file) }
        let end = ContinuousClock.now + timeout
        while flock(file, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EINTR || errno == EWOULDBLOCK, ContinuousClock.now < end else {
                throw ResolverHandoverError.notLocked(errno)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try await body()
    }
}

public enum ResolverHandoverError: Error, LocalizedError {
    case noConfiguration
    case notRecorded
    case notLocked(Int32)

    public var errorDescription: String? {
        switch self {
        case .noConfiguration: "the resolver has no configuration"
        case .notRecorded: "the next agent wouldn't find the running resolver"
        case .notLocked(let code): "another process holds the resolver's handover: \(String(cString: strerror(code)))"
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
        while let (handover, _) = waiting() {
            let remaining = handover.deadline - uptime()
            if remaining > 0 {
                await sleep(min(remaining, 5))
                continue
            }
            do {
                try await ResolverHandover.exclusively(root: root) {
                    // An agent may have taken over since the check above.
                    guard let (_, pid) = waiting() else { return }
                    logger.warning(
                        "No agent took over the host resolver in time; stopping it, so that it doesn't answer with old names",
                        metadata: ["pid": .stringConvertible(pid)])
                    // Its files stay: an agent that starts right now may be writing them.
                    await host.terminate(pid: pid, root: root)
                }
                return
            } catch {
                logger.warning(
                    "Could not stop the host resolver yet", metadata: ["error": .string(error.localizedDescription)])
                await sleep(1)
            }
        }
    }

    /// What this waits for, while no agent has taken over.
    private func waiting() -> (handover: ResolverHandover, pid: Int32)? {
        guard let handover = ResolverHandover.load(root: root), handover.token == token,
            handover.isOpen(root: root), let resolver = host.adoptable(root: root)
        else { return nil }
        return (handover, resolver.pid)
    }
}

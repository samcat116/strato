import Foundation
import Logging
import Synchronization
import Testing

@testable import StratoAgentCore

@Suite("Resolver handover")
struct ResolverHandoverTests {
    private static let program = ResolverHandover.Program(path: "/bin/coredns", executable: "/opt/coredns")

    private func withRoot(_ test: (String) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("handover-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try writeCorefile(root.path)
        try await test(root.path)
    }

    private func writeCorefile(_ root: String) throws {
        try Data("same".utf8).write(to: URL(fileURLWithPath: root + "/Corefile"), options: .atomic)
    }

    /// Waits as `resolver-expiry` does, on a clock that only its own sleeps move.
    private func expire(
        _ handover: ResolverHandover, root: String, host: FakeResolverHost, from start: TimeInterval,
        eachSleep: @escaping @Sendable (TimeInterval) -> Void = { _ in }
    ) async -> TimeInterval {
        let time = Mutex(start)
        var expiry = ResolverExpiry(root: root, token: handover.token, host: host, logger: Logger(label: "test"))
        expiry.uptime = { time.withLock { $0 } }
        expiry.sleep = { seconds in
            let now = time.withLock { time in
                time += seconds
                return time
            }
            eachSleep(now)
        }
        await expiry.run()
        return time.withLock { $0 }
    }

    @Test("CoreDNS is stopped at the deadline if no agent comes, and its files stay")
    func expires() async throws {
        try await withRoot { root in
            let host = FakeResolverHost()
            host.setAdoptable(AdoptableResolver(pid: 7))
            let handover = try ResolverHandover.begin(root: root, program: Self.program, uptime: 100)
            let end = await expire(handover, root: root, host: host, from: 100)
            #expect(end == 100 + ResolverHandover.limit)
            #expect(host.terminatedPIDs() == [7])
            #expect(FileManager.default.fileExists(atPath: root + "/Corefile"))
        }
    }

    @Test(
        "An agent that writes the same configuration again, or claims the resolver, keeps it",
        arguments: [true, false])
    func takenOver(bySync: Bool) async throws {
        try await withRoot { root in
            let host = FakeResolverHost()
            host.setAdoptable(AdoptableResolver(pid: 7))
            let handover = try ResolverHandover.begin(root: root, program: Self.program, uptime: 100)
            let end = await expire(handover, root: root, host: host, from: 100) { now in
                guard now == 110 else { return }
                #expect(throws: Never.self) {
                    if bySync { try writeCorefile(root) } else { try ResolverHandover.claim(root: root) }
                }
            }
            #expect(end == 110)
            #expect(host.terminatedPIDs().isEmpty)
        }
    }

    @Test("Agents that keep failing don't move the deadline, one that took over starts a new one")
    func deadlineIsKept() async throws {
        try await withRoot { root in
            let first = try ResolverHandover.begin(root: root, program: Self.program, uptime: 100)
            let second = try ResolverHandover.begin(root: root, program: Self.program, uptime: 500)
            #expect(second.deadline == first.deadline)
            #expect(second.token != first.token)

            // The process for the first one leaves the resolver to the second.
            let host = FakeResolverHost()
            host.setAdoptable(AdoptableResolver(pid: 7))
            #expect(await expire(first, root: root, host: host, from: 500) == 500)
            #expect(host.terminatedPIDs().isEmpty)

            try writeCorefile(root)
            let third = try ResolverHandover.begin(root: root, program: Self.program, uptime: 500)
            #expect(third.deadline == 500 + ResolverHandover.limit)
        }
    }

    @Test("A resolver that is gone leaves nothing to wait for, and none is handed over without a configuration")
    func nothingLeft() async throws {
        try await withRoot { root in
            let host = FakeResolverHost()
            let handover = try ResolverHandover.begin(root: root, program: Self.program, uptime: 100)
            #expect(await expire(handover, root: root, host: host, from: 100) == 100)
            try FileManager.default.removeItem(atPath: root + "/Corefile")
            #expect(throws: ResolverHandoverError.self) {
                try ResolverHandover.begin(root: root, program: Self.program, uptime: 100)
            }
            try ResolverHandover.claim(root: root)
        }
    }
}

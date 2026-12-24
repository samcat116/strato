import Foundation
import Synchronization
import Testing

@testable import StratoAgentCore

#if os(Linux)
import Glibc
#else
import Darwin
#endif

@Suite("Sandbox shared memory base")
struct SandboxMemoryBaseStoreTests {
    private let project = UUID()

    /// A scratch host with one snapshot memory file and a directory per jail.
    private final class Host: Sendable {
        let root: String
        let store: SandboxMemoryBaseStore
        let copies = Mutex(0)
        var source: String { root + "/memory.snap" }

        init(contents: String = "template memory") throws {
            root = NSTemporaryDirectory() + "memory-base-" + UUID().uuidString
            store = SandboxMemoryBaseStore(chrootBaseDir: root + "/jails")
            try FileManager.default.createDirectory(atPath: root + "/jails", withIntermediateDirectories: true)
            try write(contents)
        }

        deinit { try? FileManager.default.removeItem(atPath: root) }

        func write(_ contents: String) throws {
            try Data(contents.utf8).write(to: URL(fileURLWithPath: source))
        }

        func jail(_ name: String) -> String { root + "/jails/" + name }

        func stage(
            _ key: SandboxMemoryBaseStore.Key, jail name: String,
            isSourceCurrent: @escaping @Sendable () -> Bool = { true }
        ) async throws {
            try await store.stage(
                key, source: source, target: jail(name),
                copy: { from, to in
                    self.copies.withLock { $0 += 1 }
                    try FileManager.default.copyItem(atPath: from, toPath: to)
                }, isSourceCurrent: isSourceCurrent)
        }

        func info(_ path: String) throws -> stat {
            var info = stat()
            guard lstat(path, &info) == 0 else { throw CocoaError(.fileNoSuchFile) }
            return info
        }

        func names() -> [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: store.rootPath)) ?? []
        }
    }

    @Test("Sandboxes in one project load the same read-only file, copied once")
    func sharesOneInode() async throws {
        let host = try Host()
        let key = SandboxMemoryBaseStore.Key.warmTemplate(templateId: "warm-template-a", scope: project)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask { try await host.stage(key, jail: "vm\(index)") }
            }
            try await group.waitForAll()
        }

        let inodes = try Set((0..<8).map { try host.info(host.jail("vm\($0)")).st_ino })
        #expect(inodes.count == 1)
        #expect(host.copies.withLock { $0 } == 1)
        let info = try host.info(host.jail("vm0"))
        #expect(info.st_mode & 0o777 == 0o444)
        #expect(info.st_uid == geteuid())
        #expect(try info.st_ino != host.info(host.source).st_ino)
        #expect(try String(contentsOfFile: host.jail("vm7"), encoding: .utf8) == "template memory")
        #expect(host.names().count == 1)
        #expect(try host.info(host.store.rootPath).st_mode & 0o777 == 0o700)
    }

    @Test("Another project or another snapshot never gets the same file")
    func separatesScopesAndSources() async throws {
        let host = try Host()
        let snapshot = UUID().uuidString
        let keys: [SandboxMemoryBaseStore.Key] = [
            .snapshot(id: snapshot, scope: project),
            .snapshot(id: snapshot, scope: UUID()),
            .snapshot(id: UUID().uuidString, scope: project),
            .warmTemplate(templateId: snapshot, scope: project),
        ]
        for (index, key) in keys.enumerated() { try await host.stage(key, jail: "vm\(index)") }
        let inodes = try Set(keys.indices.map { try host.info(host.jail("vm\($0)")).st_ino })
        #expect(inodes.count == keys.count)
    }

    @Test("A base is dropped with its last sandbox, and only then")
    func linkCountIsTheReferenceCount() async throws {
        let host = try Host()
        let key = SandboxMemoryBaseStore.Key.snapshot(id: UUID().uuidString, scope: project)
        try await host.stage(key, jail: "vm0")
        try await host.stage(key, jail: "vm1")

        try FileManager.default.removeItem(atPath: host.jail("vm0"))
        // A new value over the same directory stands in for an agent restart.
        let restarted = SandboxMemoryBaseStore(chrootBaseDir: host.root + "/jails")
        #expect(restarted.removeUnused().isEmpty)
        #expect(host.names().count == 1)

        try FileManager.default.removeItem(atPath: host.jail("vm1"))
        #expect(restarted.removeUnused().isEmpty)
        #expect(host.names().isEmpty)

        try await host.stage(key, jail: "vm2")
        #expect(host.copies.withLock { $0 } == 2)
    }

    @Test("Memory copied from a replaced source is never published")
    func replacedSourceIsRefused() async throws {
        let host = try Host()
        let key = SandboxMemoryBaseStore.Key.warmTemplate(templateId: "warm-template-a", scope: project)
        await #expect(throws: SandboxMemoryBaseStore.StoreError.sourceChanged) {
            try await host.stage(key, jail: "vm0", isSourceCurrent: { false })
        }
        #expect(host.names().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: host.jail("vm0")))
    }

    @Test("A base that is writable or the wrong size is replaced", arguments: [true, false])
    func damagedBaseIsReplaced(writable: Bool) async throws {
        let host = try Host()
        let key = SandboxMemoryBaseStore.Key.snapshot(id: UUID().uuidString, scope: project)
        try await host.stage(key, jail: "vm0")
        let base = host.store.path(of: key)
        #expect(chmod(base, 0o644) == 0)
        if !writable {
            #expect(truncate(base, 3) == 0)
            #expect(chmod(base, 0o444) == 0)
        }

        try await host.stage(key, jail: "vm1")
        #expect(try host.info(host.jail("vm1")).st_ino != host.info(host.jail("vm0")).st_ino)
        #expect(try String(contentsOfFile: host.jail("vm1"), encoding: .utf8) == "template memory")
    }

    @Test("Deleting a checkpoint drops its memory in every project")
    func snapshotDeletionRemovesEveryScope() async throws {
        let host = try Host()
        let deleted = UUID().uuidString
        let kept = SandboxMemoryBaseStore.Key.snapshot(id: UUID().uuidString, scope: project)
        try await host.stage(.snapshot(id: deleted, scope: project), jail: "vm0")
        try await host.stage(.snapshot(id: deleted, scope: UUID()), jail: "vm1")
        try await host.stage(kept, jail: "vm2")

        try host.store.removeSnapshot(id: deleted.lowercased())
        #expect(host.names() == [kept.fileName])
        // Whoever already had it keeps it.
        #expect(try String(contentsOfFile: host.jail("vm0"), encoding: .utf8) == "template memory")
        try host.store.removeSnapshot(id: deleted)
    }

    @Test("Interrupted copies are cleared at startup without touching bases")
    func clearsAbandonedStaging() async throws {
        let host = try Host()
        let key = SandboxMemoryBaseStore.Key.snapshot(id: UUID().uuidString, scope: project)
        try await host.stage(key, jail: "vm0")
        try Data("half".utf8).write(to: URL(fileURLWithPath: host.store.rootPath + "/.staging-old"))
        #expect(host.store.removeAbandonedStaging().isEmpty)
        #expect(host.names() == [key.fileName])
    }

    @Test("A failed copy leaves nothing behind and the error reaches the caller")
    func failedCopy() async throws {
        let host = try Host()
        let key = SandboxMemoryBaseStore.Key.snapshot(id: UUID().uuidString, scope: project)
        await #expect(throws: CocoaError.self) {
            try await host.store.stage(
                key, source: host.source, target: host.jail("vm0"),
                copy: { _, to in
                    try Data("half".utf8).write(to: URL(fileURLWithPath: to))
                    throw CocoaError(.fileWriteOutOfSpace)
                })
        }
        #expect(host.names().isEmpty)
    }
}

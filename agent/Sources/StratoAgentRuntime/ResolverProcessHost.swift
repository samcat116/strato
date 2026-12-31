import Foundation
import Logging
import StratoAgentCore
import Synchronization

/// The host effects behind `ResolverSupervisor` (STR-40): files on disk, and one
/// CoreDNS in the *host* namespace serving every network on this hypervisor.
///
/// Split from the supervisor so the lifecycle above it can be asserted without a
/// namespace or a process, the shape `MetadataServerProcessSpawner` takes for
/// `MetadataServerSupervisor`. Everything here is the part a test would have had
/// to fake anyway.
struct ResolverProcessHost: ResolverHosting {
    let binaryPath: String
    let logger: Logger
    /// The running agent, also when an update has put another one in its place.
    var agentBinaryPath = "/proc/self/exe"

    // MARK: - Configuration

    /// Writes the rendered files, then deletes any zone file the rendering no
    /// longer contains.
    ///
    /// Writes are atomic per file, the `VMManifestStore` idiom: CoreDNS's `file`
    /// plugin watches these for changes and would otherwise be racing a partial
    /// write, which costs it the zone until the next edit rather than until the
    /// write finishes.
    func writeConfiguration(_ resolver: DesiredResolver, root: String) throws {
        let layout = ResolverDirectoryLayout(root: root)
        for file in resolver.files {
            let path = "\(layout.directory)/\(file.relativePath)"
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            try Data(file.contents.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        // Sweep files the rendering dropped — a zone renamed or detached, or a
        // whole network's directory once it stops wanting a resolver. The
        // Corefile stops referencing them, so they are inert to CoreDNS, but a
        // stale zone file on the host is a name an operator reading the
        // directory will believe is still served.
        let expected = ResolverSupervisionPolicy.expectedRelativePaths(resolver)
        for relative in existingRelativePaths(under: layout.zonesDirectory, root: layout.directory)
        where !expected.contains(relative) {
            try? FileManager.default.removeItem(atPath: "\(layout.directory)/\(relative)")
        }
        pruneEmptyDirectories(under: layout.zonesDirectory)
    }

    func removeConfiguration(root: String) {
        try? FileManager.default.removeItem(atPath: ResolverDirectoryLayout(root: root).directory)
    }

    /// Every rendered file currently on disk, as paths relative to the resolver
    /// root — the same shape `expectedRelativePaths` returns, so the two can be
    /// differenced directly.
    private func existingRelativePaths(under zones: String, root: String) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: zones) else { return [] }
        var found: [String] = []
        for case let entry as String in walker {
            let full = "\(zones)/\(entry)"
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: full, isDirectory: &isDirectory),
                !isDirectory.boolValue
            else { continue }
            found.append(String(full.dropFirst(root.count + 1)))
        }
        return found
    }

    /// Removes per-network zone directories left empty by the sweep, so the
    /// directory listing keeps matching what is served.
    private func pruneEmptyDirectories(under zones: String) {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: zones)) ?? []
        for entry in entries {
            let path = "\(zones)/\(entry)"
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            if contents.isEmpty { try? FileManager.default.removeItem(atPath: path) }
        }
    }

    // MARK: - Process

    func spawn(
        root: String, onExit: @escaping @Sendable () async -> Void
    ) throws -> any ResolverHandle {
        let layout = ResolverDirectoryLayout(root: root)
        // No `ip netns exec`: the resolver runs in the *host* namespace, which
        // is the whole point — forwarding upstream is then the hypervisor's own
        // routing, which a chassis namespace could never provide.
        //
        // The exit *time* is stamped from the termination handler, which is the
        // only place that knows it. The same handler wakes the supervisor so a
        // crash-looping child schedules its next backoff without waiting for a
        // desired-state reconciliation.
        let exit = ExitStamp()
        let program = ResolverProgram(path: binaryPath)
        let spawned = try ProcessRunner.spawn(
            executableURL: URL(fileURLWithPath: binaryPath),
            arguments: ["-conf", "Corefile"],
            workingDirectory: layout.directory,
            logPath: "\(layout.directory)/coredns.log",
            onExit: { _ in
                exit.stamp()
                Task { await onExit() }
            })
        do {
            try program.write(root: root)
            try Data(String(spawned.processIdentifier).utf8)
                .write(to: URL(fileURLWithPath: layout.pidFilePath), options: .atomic)
        } catch {
            logger.warning(
                "Could not record resolver ownership; update handoff unavailable",
                metadata: ["error": .string(error.localizedDescription)])
        }
        return SpawnedResolverHandle(process: spawned, exit: exit)
    }

    /// Only adopt the recorded process with the exact executable, arguments,
    /// effective process owner and resolver directory used by spawn. The basename
    /// or a substring in an unrelated process's command line is not ownership.
    func adoptable(root: String) -> AdoptableResolver? {
        guard let pid = recordedPID(root: root), let running = running(pid: pid, root: root) else { return nil }
        return AdoptableResolver(
            pid: pid, isOutdated: running.isReplaced || running.program != ResolverProgram(path: binaryPath))
    }

    private func recordedPID(root: String) -> Int32? {
        (try? String(contentsOfFile: ResolverDirectoryLayout(root: root).pidFilePath, encoding: .utf8))
            .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    func isAlive(pid: Int32, root: String) -> Bool { running(pid: pid, root: root) != nil }

    /// What the process runs, and whether another file has taken its place since.
    /// Nil if it isn't this host's resolver.
    private func running(pid: Int32, root: String) -> (program: ResolverProgram, isReplaced: Bool)? {
        let proc = "/proc/\(pid)"
        let ownProc = "/proc/\(ProcessInfo.processInfo.processIdentifier)"
        let files = FileManager.default
        guard ProcessRunner.isAlive(pid: pid),
            let owner = try? files.attributesOfItem(atPath: proc)[.ownerAccountID] as? NSNumber,
            let ownOwner = try? files.attributesOfItem(atPath: ownProc)[.ownerAccountID] as? NSNumber,
            owner == ownOwner,
            let cwd = try? files.destinationOfSymbolicLink(atPath: "\(proc)/cwd"),
            cwd == URL(fileURLWithPath: root).resolvingSymlinksInPath().path,
            let executable = try? files.destinationOfSymbolicLink(atPath: "\(proc)/exe"),
            let data = files.contents(atPath: "\(proc)/cmdline")
        else { return nil }
        let arguments = String(decoding: data, as: UTF8.self).split(separator: "\0").map(String.init)
        for program in [ResolverProgram(path: binaryPath), ResolverProgram.load(root: root)].compactMap(\.self)
        where arguments == [program.path, "-conf", "Corefile"] {
            if executable == program.executable { return (program, false) }
            // How the kernel names a file that is gone.
            if executable == program.executable + " (deleted)" { return (program, true) }
        }
        return nil
    }

    func handOver(pid: Int32, root: String, latest: TimeInterval?) async throws {
        try await ResolverHandover.exclusively(root: root) {
            guard recordedPID(root: root) == pid, let running = running(pid: pid, root: root) else {
                throw ResolverHandoverError.notRecorded
            }
            // Again, because an agent from before this file may have started it.
            try running.program.write(root: root)
            let handover = try ResolverHandover.begin(root: root, latest: latest)
            _ = try ProcessRunner.spawn(
                executableURL: URL(fileURLWithPath: agentBinaryPath),
                arguments: ["resolver-expiry", "--directory", root, "--token", handover.token.uuidString])
        }
    }

    func claim(root: String) async throws -> TimeInterval? { try await ResolverHandover.claim(root: root) }

    /// Recheck ownership before signaling an adopted process, including before
    /// escalation. Rechecking narrows the PID-reuse race; a pidfd-based
    /// lifecycle would be needed to eliminate it atomically.
    func terminate(pid: Int32, root: String) async {
        await ProcessRunner.terminateProcess(pid: pid) {
            self.isAlive(pid: pid, root: root)
        }
    }
}

/// When a child exited, written once from its termination handler.
private final class ExitStamp: Sendable {
    private let value = Mutex<Date?>(nil)

    func stamp() {
        value.withLock { value in
            if value == nil { value = Date() }
        }
    }

    var date: Date? {
        value.withLock { $0 }
    }
}

/// A CoreDNS this agent forked.
private struct SpawnedResolverHandle: ResolverHandle {
    let process: ProcessRunner.SpawnedProcess
    let exit: ExitStamp

    var isRunning: Bool { process.isRunning }
    var processIdentifier: Int32 { process.processIdentifier }
    var exitedAt: Date? { exit.date }
    func terminate() async { await process.terminate() }
}

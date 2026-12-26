import Foundation
import Logging
import StratoShared

/// A no-op sandbox runtime that behaves like a real driver without ever
/// touching Firecracker — the sandbox counterpart of `MockHypervisorService`,
/// and the backend behind simulation mode's sandbox capability (issue #470).
/// It lets a fleet of dummy agents attract sandbox placements so sandbox
/// scheduling, reconciliation, exec bridging, and log shipping can be
/// scale-tested without a single real microVM.
///
/// Like the mock hypervisor it tracks each sandbox's spec and status so it
/// stays faithful to what the reconciler depends on: `getSandboxStatus()`
/// reflects the last lifecycle transition (so the reconciler converges instead
/// of looping), and every operation is idempotent at the "already satisfied"
/// level (level-triggered syncs re-drive any step whose effect was not yet
/// observed). Capacity accounting needs no help here — sandbox reservations
/// come from the agent's manifest, not from the runtime.
///
/// The exec surface honors the `SandboxRuntimeService` session contract
/// exactly — `.started`, then `.output`*, then **exactly one** terminal event
/// — because a session that emits zero or two terminal events wedges the
/// control plane's session teardown. Non-tty sessions run as one-shots
/// (echo the command, exit 0); tty sessions stay interactive (echo stdin back
/// as stdout) until EOF, `closeExec`, or sandbox teardown.
public actor MockSandboxRuntime: SandboxRuntimeService {
    private let logger: Logger

    /// Optional artificial delays so a simulated fleet exhibits boot/shutdown
    /// latency the control plane's operation tracking has to wait out.
    /// Defaults mirror `MockHypervisorService`.
    private let bootDelay: Duration
    private let shutdownDelay: Duration

    /// When set, a booted workload "runs to completion": its status flips to
    /// `.exited` (code 0) this long after boot, exercising the one-shot
    /// workload path (`exited` status + `exitCode` reporting). Nil means
    /// workloads run until stopped.
    private let workloadLifetime: Duration?

    /// When set, every running sandbox emits one synthetic workload log line
    /// per interval while the control plane is connected — the load source for
    /// scale-testing log shipping. Nil disables emission.
    private let logInterval: Duration?

    /// Sandboxes this mock is "managing", with the spec they were created from
    /// and their current lifecycle status.
    private struct MockSandbox {
        var spec: SandboxSpec
        var status: SandboxStatus
        var exitCode: Int?
        /// The NICs the orchestrator realized before the runtime was called.
        /// Recorded rather than ignored so a test can assert what the runtime
        /// was handed (issue STR-100).
        var networkAttachments: [ResolvedNetworkAttachment] = []
        /// Monotonic per-sandbox line counter, so emitted log lines are
        /// distinguishable and survive suspend/resume like the real follow's
        /// seq checkpoint.
        var logLinesEmitted: Int = 0
    }
    private var sandboxes: [String: MockSandbox] = [:]

    /// Snapshots this mock has "taken" (issue #426), remembering the workload
    /// state at checkpoint time so a restore can reproduce it — the observable
    /// contract of a real checkpoint, minus the artifacts.
    private struct MockSnapshot {
        var sandboxId: String
        var capturedStatus: SandboxStatus
        var capturedExitCode: Int?
        var memoryBytes: Int64
    }
    private var snapshots: [String: MockSnapshot] = [:]

    /// Live interactive (tty) exec sessions. One-shot (non-tty) sessions end
    /// inside `startExec` and are never stored.
    private struct ExecSession {
        var sandboxId: String
        var events: @Sendable (SandboxExecEvent) -> Void
    }
    private var execSessions: [String: ExecSession] = [:]
    private var byteStreams: [String: (sandboxId: String, stream: any GuestByteStream)] = [:]
    /// Uploads by sandbox and path. An archive is kept as it is, not unpacked.
    private var files: [String: [String: MockFileStream.Upload]] = [:]

    /// Tombstones for sessions that already ended (one-shot completion, EOF,
    /// close, or teardown), so a replayed `startExec` for a finished session
    /// cannot emit a second terminal event — session ids are minted per attach
    /// by the control plane, and each may see at most one terminal. Bounded
    /// FIFO: replays are near-in-time, so evicting old ids is safe and keeps a
    /// long-lived fleet from growing this without limit.
    private var completedExecSessions: Set<String> = []
    private var completedExecSessionOrder: [String] = []
    private static let completedExecSessionLimit = 1024

    private var logHandler: (@Sendable (String, String, String) -> Void)?
    /// One emitter task per running sandbox while the control plane is
    /// connected; suspended (cancelled) on disconnect, mirroring the real
    /// runtime's follow quiesce.
    private var logEmitters: [String: Task<Void, Never>] = [:]
    /// Pending one-shot workload-exit transitions (`workloadLifetime`).
    private var lifetimeTasks: [String: Task<Void, Never>] = [:]
    private var controlPlaneIsConnected = false

    public init(
        logger: Logger,
        bootDelay: Duration = .milliseconds(500),
        shutdownDelay: Duration = .milliseconds(200),
        workloadLifetime: Duration? = nil,
        logInterval: Duration? = nil
    ) {
        self.logger = logger
        self.bootDelay = bootDelay
        self.shutdownDelay = shutdownDelay
        self.workloadLifetime = workloadLifetime
        self.logInterval = logInterval
        logger.warning("Sandbox runtime running in mock mode - no real sandboxes will be created")
    }

    // MARK: - Lifecycle

    public func createSandbox(
        sandboxId: String,
        spec: SandboxSpec,
        registryCredential: RegistryCredential?,
        networkAttachments: [ResolvedNetworkAttachment]
    ) async throws {
        // Firecracker can only open a TAP by name, so a NIC the
        // orchestrator degraded to user-mode (no network service, or
        // `network_mode = "user"`) is not realizable. Refusing here keeps
        // simulation from validating a config that fails on real hardware.
        if let nic = networkAttachments.first, !nic.attachment.isTap {
            throw SandboxRuntimeError.networkingUnsupported(
                "this agent realized the sandbox's NIC as \(nic.attachment), but a jailed "
                    + "Firecracker can only open a TAP by name inside its namespace")
        }
        logger.info("Creating mock sandbox (mock mode)", metadata: ["strato.sandbox.id": .string(sandboxId)])
        if var existing = sandboxes[sandboxId] {
            // Replayed create: refresh the spec, never regress the status.
            existing.spec = spec
            existing.networkAttachments = networkAttachments
            sandboxes[sandboxId] = existing
            return
        }
        sandboxes[sandboxId] = MockSandbox(
            spec: spec, status: .stopped, networkAttachments: networkAttachments)
    }

    /// The NICs `createSandbox` was handed for a sandbox, for tests.
    public func networkAttachments(sandboxId: String) -> [ResolvedNetworkAttachment] {
        sandboxes[sandboxId]?.networkAttachments ?? []
    }

    public func bootSandbox(sandboxId: String) async throws {
        guard let sandbox = sandboxes[sandboxId] else {
            throw SandboxRuntimeError.sandboxNotFound(sandboxId)
        }
        guard sandbox.status != .running else { return }
        logger.info("Booting mock sandbox (mock mode)", metadata: ["strato.sandbox.id": .string(sandboxId)])
        try await Task.sleep(for: bootDelay)  // Simulate boot delay
        markRunning(sandboxId)
    }

    public func shutdownSandbox(sandboxId: String) async throws {
        guard let sandbox = sandboxes[sandboxId] else {
            throw SandboxRuntimeError.sandboxNotFound(sandboxId)
        }
        guard sandbox.status != .stopped else { return }
        logger.info("Shutting down mock sandbox (mock mode)", metadata: ["strato.sandbox.id": .string(sandboxId)])
        // Delay first, teardown after: the sleep throws on cancellation, and
        // tearing down before it could leave a cancelled shutdown with a
        // "running" sandbox whose emitter and exec sessions are already gone.
        // It also keeps the workload live through the graceful-stop window,
        // like a real guest.
        try await Task.sleep(for: shutdownDelay)  // Simulate shutdown delay
        endWorkloadActivity(sandboxId: sandboxId, execCloseReason: "sandbox stopped")
        sandboxes[sandboxId]?.status = .stopped
    }

    public func deleteSandbox(sandboxId: String) async throws {
        logger.info("Deleting mock sandbox (mock mode)", metadata: ["strato.sandbox.id": .string(sandboxId)])
        endWorkloadActivity(sandboxId: sandboxId, execCloseReason: "sandbox deleted")
        sandboxes.removeValue(forKey: sandboxId)
    }

    /// Re-adopts a sandbox across an agent restart. Like the mock hypervisor,
    /// there is no process to reattach — the mock resumes tracking the spec
    /// and reports the sandbox running, so a simulated agent restart converges
    /// exactly like a real one.
    public func adoptSandbox(sandboxId: String, spec: SandboxSpec) async throws -> SandboxStatus {
        logger.info("Re-adopting mock sandbox (mock mode)", metadata: ["strato.sandbox.id": .string(sandboxId)])
        sandboxes[sandboxId] = MockSandbox(spec: spec, status: .stopped)
        markRunning(sandboxId)
        return .running
    }

    public func getSandboxStatus(sandboxId: String) async throws -> SandboxStatus {
        guard let sandbox = sandboxes[sandboxId] else {
            throw SandboxRuntimeError.sandboxNotFound(sandboxId)
        }
        return sandbox.status
    }

    public func exitCode(sandboxId: String) async -> Int? {
        sandboxes[sandboxId]?.exitCode
    }

    /// Transition to `.running` and start the running-state side activity
    /// (log emission, the optional one-shot lifetime clock).
    private func markRunning(_ sandboxId: String) {
        guard sandboxes[sandboxId] != nil else { return }
        sandboxes[sandboxId]?.status = .running
        sandboxes[sandboxId]?.exitCode = nil
        startLogEmitter(sandboxId: sandboxId)
        scheduleWorkloadExit(sandboxId: sandboxId)
    }

    /// Stop everything tied to a running workload: the log emitter, the
    /// lifetime clock, and every live exec session (each session's control
    /// plane side gets exactly one `.closed` with the reason).
    private func endWorkloadActivity(sandboxId: String, execCloseReason: String) {
        stopLogEmitter(sandboxId: sandboxId)
        lifetimeTasks.removeValue(forKey: sandboxId)?.cancel()
        for (sessionId, session) in execSessions where session.sandboxId == sandboxId {
            execSessions.removeValue(forKey: sessionId)
            recordCompletedExecSession(sessionId)
            session.events(.closed(reason: execCloseReason))
        }
        for (sessionId, entry) in byteStreams where entry.sandboxId == sandboxId {
            byteStreams.removeValue(forKey: sessionId)
            Task { await entry.stream.close() }
        }
    }

    /// Tombstone a finished session id (bounded FIFO eviction).
    private func recordCompletedExecSession(_ sessionId: String) {
        guard completedExecSessions.insert(sessionId).inserted else { return }
        completedExecSessionOrder.append(sessionId)
        if completedExecSessionOrder.count > Self.completedExecSessionLimit {
            completedExecSessions.remove(completedExecSessionOrder.removeFirst())
        }
    }

    private func scheduleWorkloadExit(sandboxId: String) {
        guard let workloadLifetime else { return }
        lifetimeTasks[sandboxId]?.cancel()
        lifetimeTasks[sandboxId] = Task { [weak self] in
            try? await Task.sleep(for: workloadLifetime)
            guard !Task.isCancelled else { return }
            await self?.workloadExited(sandboxId: sandboxId)
        }
    }

    private func workloadExited(sandboxId: String) {
        guard let sandbox = sandboxes[sandboxId], sandbox.status == .running else { return }
        logger.info("Mock sandbox workload exited (mock mode)", metadata: ["strato.sandbox.id": .string(sandboxId)])
        endWorkloadActivity(sandboxId: sandboxId, execCloseReason: "sandbox workload exited")
        sandboxes[sandboxId]?.status = .exited
        sandboxes[sandboxId]?.exitCode = 0
    }

    // MARK: - Snapshots / checkpoint-resume (issue #426)

    public func snapshotSandbox(
        sandboxId: String, snapshotId: String, mode: SandboxSnapshotMode
    ) async throws -> SandboxSnapshotResult {
        guard let sandbox = sandboxes[sandboxId] else {
            throw SandboxRuntimeError.sandboxNotFound(sandboxId)
        }
        logger.info(
            "Checkpointing mock sandbox (mock mode)",
            metadata: [
                "strato.sandbox.id": .string(sandboxId),
                "snapshotId": .string(snapshotId),
                "mode": .string(mode.protocolValue),
            ])
        snapshots[snapshotId] = MockSnapshot(
            sandboxId: sandboxId,
            capturedStatus: sandbox.status,
            capturedExitCode: sandbox.exitCode,
            memoryBytes: sandbox.spec.memoryBytes)
        if mode == .stop, sandbox.status == .running {
            // Checkpoint-and-stop, like the real runtime leaving the microVM
            // paused after the capture.
            endWorkloadActivity(sandboxId: sandboxId, execCloseReason: "sandbox checkpoint")
            sandboxes[sandboxId]?.status = .stopped
        }
        // Plausible-but-fake sizes: the memory file dominates a real
        // checkpoint, so quota-path scale tests see realistic magnitudes.
        return SandboxSnapshotResult(
            memorySizeBytes: sandbox.spec.memoryBytes,
            vmstateSizeBytes: 8 * 1024 * 1024,
            rootfsSizeBytes: 256 * 1024 * 1024,
            storagePath: "/simulated/sandboxes/\(sandboxId)/snapshots/\(snapshotId)",
            firecrackerVersion: "simulated",
            guestControlProtocolVersion: SandboxGuestControlProtocol.currentVersion,
            forkLayoutVersion: SandboxSnapshotForkLayout.currentVersion,
            guestCredentialNotAfter: SandboxCredentialLedger.noneHeld)
    }

    public func restoreSandbox(
        sandboxId: String, snapshotId: String,
        artifacts: [SandboxSnapshotArtifactDescriptor]?,
        networkAttachments: [ResolvedNetworkAttachment]
    ) async throws {
        guard sandboxes[sandboxId] != nil else {
            throw SandboxRuntimeError.sandboxNotFound(sandboxId)
        }
        // The caller re-realizes the NIC before every restore, so the mock
        // records it the way `createSandbox` does — a simulated agent restart
        // then reports the attachment a real one would have.
        if !networkAttachments.isEmpty {
            sandboxes[sandboxId]?.networkAttachments = networkAttachments
        }
        // A cross-agent restore (issue #428) hands this host download
        // descriptors for the exported copy; the mock "stages" it by minting
        // a local snapshot record instead of downloading bytes.
        if snapshots[snapshotId] == nil, artifacts != nil {
            snapshots[snapshotId] = MockSnapshot(
                sandboxId: sandboxId,
                capturedStatus: .running,
                capturedExitCode: nil,
                memoryBytes: sandboxes[sandboxId]?.spec.memoryBytes ?? 0)
        }
        guard let snapshot = snapshots[snapshotId], snapshot.sandboxId == sandboxId else {
            throw SandboxRuntimeError.snapshotNotFound(sandboxId: sandboxId, snapshotId: snapshotId)
        }
        logger.info(
            "Restoring mock sandbox from snapshot (mock mode)",
            metadata: ["strato.sandbox.id": .string(sandboxId), "snapshotId": .string(snapshotId)])
        // The restored guest replaces whatever was running.
        endWorkloadActivity(sandboxId: sandboxId, execCloseReason: "sandbox restore")
        sandboxes[sandboxId]?.status = snapshot.capturedStatus
        sandboxes[sandboxId]?.exitCode = snapshot.capturedExitCode
        if snapshot.capturedStatus == .running {
            markRunning(sandboxId)
        }
    }

    public func exportSandboxSnapshot(
        sandboxId: String, snapshotId: String,
        uploads: [SandboxSnapshotArtifactUploadTarget]
    ) async throws {
        guard let snapshot = snapshots[snapshotId], snapshot.sandboxId == sandboxId else {
            throw SandboxRuntimeError.snapshotNotFound(sandboxId: sandboxId, snapshotId: snapshotId)
        }
        // No bytes to move in mock mode; the real runtime PUTs each artifact
        // to its pre-signed target.
        logger.info(
            "Exporting mock sandbox snapshot (mock mode)",
            metadata: [
                "strato.sandbox.id": .string(sandboxId),
                "snapshotId": .string(snapshotId),
                "uploads": .stringConvertible(uploads.count),
            ])
    }

    public func deleteSandboxSnapshot(sandboxId: String, snapshotId: String) async throws {
        // Idempotent, like the real artifact removal.
        snapshots.removeValue(forKey: snapshotId)
    }

    // MARK: - Exec sessions

    public func startExec(
        sandboxId: String,
        sessionId: String,
        request: SandboxExecRequest,
        events: @escaping @Sendable (SandboxExecEvent) -> Void
    ) async throws {
        guard let sandbox = sandboxes[sandboxId] else {
            throw SandboxRuntimeError.sandboxNotFound(sandboxId)
        }
        guard execSessions[sessionId] == nil, !completedExecSessions.contains(sessionId) else {
            // Session ids are minted per attach by the control plane; a
            // duplicate start is a stream replay we must not double-bridge —
            // whether the session is still live or already ended (re-running a
            // finished one-shot would emit a second terminal event).
            return
        }
        guard sandbox.status == .running else {
            // The real runtime's guest connection would fail on a sandbox
            // that is not running; surface the same refusal.
            throw SandboxRuntimeError.sandboxNotFound("\(sandboxId) (not running)")
        }

        logger.info(
            "Starting mock sandbox exec session (mock mode)",
            metadata: [
                "strato.sandbox.id": .string(sandboxId),
                "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                "tty": .stringConvertible(request.tty),
            ])

        // Confirmed "spawn": report `.started` before any output. The Agent's
        // pump serializes delivery, so emitting the whole session synchronously
        // preserves the per-session event order the contract requires.
        events(.started)
        if request.tty {
            // Interactive: the session stays live and echoes stdin back as
            // stdout until EOF, closeExec, or sandbox teardown.
            execSessions[sessionId] = ExecSession(sandboxId: sandboxId, events: events)
        } else {
            // One-shot: echo the command and exit — the session's single
            // terminal event. Tombstoned so a replayed start cannot re-run it.
            recordCompletedExecSession(sessionId)
            let line = "simulated exec: \(request.command.joined(separator: " "))\n"
            events(.output(stream: "stdout", data: Data(line.utf8)))
            events(.exited(code: 0))
        }
    }

    public func sendExecInput(sessionId: String, data: Data?, eof: Bool) async throws {
        guard let session = execSessions[sessionId] else {
            throw SandboxRuntimeError.execSessionNotFound(sessionId)
        }
        if let data, !data.isEmpty {
            session.events(.output(stream: "stdout", data: data))
        }
        if eof {
            // Stdin EOF ends the interactive workload, like `cat`: the exit
            // is the session's single terminal event.
            execSessions.removeValue(forKey: sessionId)
            recordCompletedExecSession(sessionId)
            session.events(.exited(code: 0))
        }
    }

    public func resizeExec(sessionId: String, rows: Int, cols: Int) async throws {
        guard execSessions[sessionId] != nil else {
            throw SandboxRuntimeError.execSessionNotFound(sessionId)
        }
        // Accepted and discarded — nothing to resize.
    }

    public func closeExec(sessionId: String) async {
        // Idempotent; no event is emitted for a session closed this way (the
        // requester already knows). Still tombstoned: the session is over, so
        // a replayed start must not resurrect it.
        guard execSessions.removeValue(forKey: sessionId) != nil else { return }
        recordCompletedExecSession(sessionId)
    }

    // MARK: - Byte streams

    public func openStream(
        sandboxId: String, sessionId: String, target: SandboxStreamTarget
    ) async throws -> any GuestByteStream {
        guard sandboxes[sandboxId]?.status == .running else {
            throw SandboxRuntimeError.sandboxNotFound("\(sandboxId) (not running)")
        }
        let stream: any GuestByteStream
        switch target.kind {
        case .port(let target): stream = MockPortStream(port: target.port)
        case .writeFiles(let target):
            stream = MockFileStream { [weak self] contents in
                let upload = MockFileStream.Upload(
                    contents: contents, isArchive: target.archive, mode: target.optionalMode)
                await self?.store(upload, at: target.path, in: sandboxId)
            }
        case .readFiles(let target): stream = MockFileStream(sending: files[sandboxId]?[target.path], from: target.path)
        case nil: throw SandboxStreamError(.unsupported)
        }
        byteStreams[sessionId] = (sandboxId, stream)
        return stream
    }

    private func store(_ upload: MockFileStream.Upload, at path: String, in sandboxId: String) {
        files[sandboxId, default: [:]][path] = upload
    }

    public func closeStream(sessionId: String) async {
        await byteStreams.removeValue(forKey: sessionId)?.stream.close()
    }

    // MARK: - Control-plane connectivity

    public func controlPlaneDisconnected() async {
        controlPlaneIsConnected = false
        // Exec sessions: their frontends are unreachable and the control plane
        // cannot send guestExecClose over the dead socket — end them, as the
        // real runtime does (the .closed events are dropped by the dead send
        // path, which is fine).
        for (sessionId, session) in execSessions {
            execSessions.removeValue(forKey: sessionId)
            recordCompletedExecSession(sessionId)
            session.events(.closed(reason: "control plane disconnected"))
        }
        // Log emission: suspend, keeping each sandbox's line counter, so
        // emission resumes where it left off — the analogue of the real
        // follow's seq checkpoint.
        for sandboxId in Array(logEmitters.keys) {
            stopLogEmitter(sandboxId: sandboxId)
        }
    }

    public func controlPlaneConnected() async {
        controlPlaneIsConnected = true
        for (sandboxId, sandbox) in sandboxes where sandbox.status == .running {
            startLogEmitter(sandboxId: sandboxId)
        }
    }

    // MARK: - Workload log emission

    public func setSandboxLogHandler(_ handler: @escaping @Sendable (String, String, String) -> Void) async {
        logHandler = handler
    }

    /// Start the sandbox's synthetic log emitter, if emission is configured
    /// and the control plane is connected. Idempotent — an emitter that is
    /// already running is left alone.
    private func startLogEmitter(sandboxId: String) {
        guard let logInterval, controlPlaneIsConnected, logEmitters[sandboxId] == nil else { return }
        logEmitters[sandboxId] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: logInterval)
                guard !Task.isCancelled else { return }
                await self?.emitLogLine(sandboxId: sandboxId)
            }
        }
    }

    private func stopLogEmitter(sandboxId: String) {
        logEmitters.removeValue(forKey: sandboxId)?.cancel()
    }

    private func emitLogLine(sandboxId: String) {
        // Re-check the connection: a disconnect cancels the emitter, but a
        // callback already queued on the actor still runs — drop it instead of
        // emitting one late line into a dead send path.
        guard controlPlaneIsConnected, let logHandler else { return }
        guard let sandbox = sandboxes[sandboxId], sandbox.status == .running else { return }
        let line = sandbox.logLinesEmitted + 1
        sandboxes[sandboxId]?.logLinesEmitted = line
        logHandler(sandboxId, "stdout", "simulated workload log line \(line)")
    }
}

/// Every port of a mock sandbox is a small web server that answers the first
/// thing it is sent and hangs up.
private actor MockPortStream: GuestByteStream {
    private var reply: Data?
    private var waiting: CheckedContinuation<Void, Never>?
    private var closed = false
    private let port: UInt32

    init(port: UInt32) {
        self.port = port
    }

    func read() async throws -> Data? {
        while reply == nil, !closed {
            await withCheckedContinuation { waiting = $0 }
        }
        defer { reply = Data() }
        return reply.flatMap { $0.isEmpty ? nil : $0 }
    }

    func write(_ data: Data) async throws {
        guard reply == nil else { return }
        let body = "Simulated sandbox, port \(port)\n"
        let head = [
            "HTTP/1.1 200 OK", "Content-Type: text/plain", "Content-Length: \(body.utf8.count)", "Connection: close",
        ]
        reply = Data((head.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
        wake()
    }

    func endWriting() async throws {}

    func close() async {
        closed = true
        wake()
    }

    private func wake() {
        waiting?.resume()
        waiting = nil
    }
}

/// One transfer to or from a mock sandbox, which remembers what it was sent.
private actor MockFileStream: GuestByteStream {
    struct Upload {
        let contents: Data
        let isArchive: Bool
        let mode: UInt32?
    }

    private var output: [Data] = []
    private var ended = false
    private var received = Data()
    private var waiting: CheckedContinuation<Void, Never>?
    private let store: (@Sendable (Data) async -> Void)?

    init(store: @escaping @Sendable (Data) async -> Void) {
        self.store = store
    }

    init(sending upload: Upload?, from path: String) {
        store = nil
        ended = true
        if let upload {
            let reply = SandboxFileTransferReply.content(
                isArchive: upload.isArchive, size: UInt64(upload.contents.count), mode: upload.mode ?? 0o644)
            output = [reply.encodedLine(), upload.contents]
        } else {
            output = [SandboxFileTransferReply.failed(.notFound, "\(path): no such file or directory").encodedLine()]
        }
    }

    func read() async throws -> Data? {
        while output.isEmpty, !ended {
            await withCheckedContinuation { waiting = $0 }
        }
        return output.isEmpty ? nil : output.removeFirst()
    }

    func write(_ data: Data) async throws {
        received.append(data)
    }

    func endWriting() async throws {
        guard let store else { return }
        await store(received)
        output.append(SandboxFileTransferReply.stored(entries: 1).encodedLine())
        finish()
    }

    func close() async {
        finish()
    }

    private func finish() {
        ended = true
        waiting?.resume()
        waiting = nil
    }
}

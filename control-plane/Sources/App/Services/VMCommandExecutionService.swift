import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Owns the live capture window for durable, non-interactive VM commands.
/// PostgreSQL owns status; this actor owns the bounded bytes of each running
/// snapshot until the terminal result is durably committed.
actor VMCommandExecutionService {
    static let outputLimitBytes = GuestExecRecordedStateMessage.outputLimitBytes
    static let aggregateOutputLimitBytes = 16 * outputLimitBytes
    static let maxBufferedExecutions = 64
    static let completionBudget: TimeInterval = 300
    static let timeoutReason = "Command execution timed out"

    struct BufferStats: Sendable {
        let states: Int
        let capturedBytes: Int
        let stateShedTotal: Int
        let outputShedTotal: Int
    }

    private struct CaptureKey: Hashable, Sendable {
        let executionID: UUID
        let agentKey: String
    }

    private enum PayloadRevisionPolicy {
        /// The bytes are a complete agent snapshot at this revision.
        case authoritative(Int64)
        /// A session close carries no revision, so it may only finish the
        /// exact payload its capture was built from.
        case unversioned(expectedRevision: Int64?)
    }

    private struct Capture {
        let agentKey: String
        var deadline: Date
        var stdout = Data()
        var stderr = Data()
        var truncated = false
        /// Highest full agent snapshot represented by these bytes, used to
        /// reject delayed local running frames.
        var authoritativeRevision: Int64? = nil
        /// Database compare-and-write rule for the next persistence attempt.
        var revisionPolicy: PayloadRevisionPolicy = .unversioned(expectedRevision: nil)
        /// Actor-local ABA guard. Every dictionary write receives a new token,
        /// so a sweep cannot evict a capture that changed while it awaited I/O.
        var mutationToken: UInt64 = 0

        mutating func prepareForUnversionedClose() {
            if case .authoritative(let revision) = revisionPolicy {
                revisionPolicy = .unversioned(expectedRevision: revision)
            }
        }

        mutating func append(_ data: Data, stream: String) {
            let remaining = max(0, VMCommandExecutionService.outputLimitBytes - stdout.count - stderr.count)
            if data.count > remaining { truncated = true }
            guard remaining > 0 else { return }
            let accepted = data.prefix(remaining)
            if stream == "stderr" {
                stderr.append(contentsOf: accepted)
            } else {
                stdout.append(contentsOf: accepted)
            }
        }
    }

    private enum PersistenceOutcome: Equatable {
        case persisted
        case duplicate
        case discarded
    }

    private struct StalePayloadWrite: Error {}

    private enum RunningClassification {
        case pending(deadline: Date, acceptsSnapshot: Bool)
        case terminal
        case unknown
    }

    private struct Claimed: Decodable { let id: UUID }
    private struct TimestampedClaim: Decodable {
        let id: UUID
        let completedAt: Date
        enum CodingKeys: String, CodingKey {
            case id
            case completedAt = "completed_at"
        }
    }
    private struct CompletionCandidate: Decodable {
        let status: String
        let timedOutBySweeper: Bool
        enum CodingKeys: String, CodingKey {
            case status
            case timedOutBySweeper = "timed_out_by_sweeper"
        }
    }
    private struct TimedOut: Decodable {
        let id: UUID
        let agentKey: String
        let completedAt: Date
        enum CodingKeys: String, CodingKey {
            case id
            case agentKey = "agent_key"
            case completedAt = "completed_at"
        }
    }

    private struct CompletedTransition: Sendable {
        let context: VMGuestExecutionAuditContext
        let correctsTimeout: Bool
        let timestamp: Date
    }

    private struct CompletionPersistence: Sendable {
        let outcome: PersistenceOutcome
        let transition: CompletedTransition?
    }

    private struct FailurePersistence: Sendable {
        let outcome: PersistenceOutcome
        let transition: FailedTransition?
    }

    private struct TimedOutTransition: Sendable {
        let id: UUID
        let agentKey: String
        let context: VMGuestExecutionAuditContext
        let timestamp: Date
    }

    private struct FailedTransition: Sendable {
        let context: VMGuestExecutionAuditContext
        let correctsTimeout: Bool
        let timestamp: Date
    }

    private let app: Application
    private let sendEnvelope: @Sendable (MessageEnvelope, String) async throws -> Void
    private let beforeClassifySnapshot: (@Sendable () async throws -> Void)?
    private let beforePersistResult: (@Sendable () async throws -> Void)?
    private let retryDelay: Duration
    private var captures: [UUID: Capture] = [:]
    private var stateShedTotal = 0
    private var outputShedTotal = 0
    private var nextCaptureMutationToken: UInt64 = 0

    init(
        app: Application,
        sendEnvelope: (@Sendable (MessageEnvelope, String) async throws -> Void)? = nil,
        beforeClassifySnapshot: (@Sendable () async throws -> Void)? = nil,
        beforePersistResult: (@Sendable () async throws -> Void)? = nil,
        retryDelay: Duration = .seconds(1)
    ) {
        self.app = app
        self.beforeClassifySnapshot = beforeClassifySnapshot
        self.beforePersistResult = beforePersistResult
        self.retryDelay = retryDelay
        self.sendEnvelope =
            sendEnvelope ?? { [weak app] envelope, agentKey in
                guard let app else { throw CancellationError() }
                try await app.replicaBridge.deliver(envelope, agentKey: agentKey)
            }
    }

    @discardableResult
    private func storeCapture(_ unstampedCapture: Capture, id: UUID) -> Bool {
        let key = CaptureKey(executionID: id, agentKey: unstampedCapture.agentKey)
        if captures[id] == nil, captures.count >= Self.maxBufferedExecutions {
            recordStateShedding(key: key, reason: "recorded capture capacity exhausted")
            return false
        }

        var capture = unstampedCapture
        let existingBytes = captures[id].map(Self.capturedByteCount) ?? 0
        let aggregateRemaining = max(
            0, Self.aggregateOutputLimitBytes - (liveCapturedByteCount - existingBytes))
        let captureBytes = Self.capturedByteCount(capture)
        if captureBytes > aggregateRemaining {
            // Retaining a compacted actor-local copy would let the timeout
            // sweep replace a fuller durable row at the same revision.
            captures.removeValue(forKey: id)
            recordOutputShedding(
                key: key, droppedBytes: captureBytes - aggregateRemaining)
            return false
        }
        nextCaptureMutationToken &+= 1
        capture.mutationToken = nextCaptureMutationToken
        captures[id] = capture
        return true
    }

    @discardableResult
    private func storeNewerAuthoritativeCapture(_ capture: Capture, id: UUID) -> Bool {
        guard let revision = capture.authoritativeRevision else { return false }
        if let currentRevision = captures[id]?.authoritativeRevision,
            currentRevision >= revision
        {
            return false
        }
        return storeCapture(capture, id: id)
    }

    private func removeCaptureUnlessNewer(id: UUID, than revision: Int64) {
        guard let currentRevision = captures[id]?.authoritativeRevision,
            currentRevision > revision
        else {
            captures.removeValue(forKey: id)
            return
        }
    }

    private static func capturedByteCount(_ capture: Capture) -> Int {
        capture.stdout.count + capture.stderr.count
    }

    private var liveCapturedByteCount: Int {
        captures.values.reduce(into: 0) { $0 += Self.capturedByteCount($1) }
    }

    func bufferStats() -> BufferStats {
        BufferStats(
            states: captures.count,
            capturedBytes: liveCapturedByteCount,
            stateShedTotal: stateShedTotal,
            outputShedTotal: outputShedTotal)
    }

    private func recordStateShedding(key: CaptureKey, reason: String) {
        stateShedTotal += 1
        guard stateShedTotal == 1 || stateShedTotal.isMultiple(of: 100) else { return }
        app.logger.warning(
            "VM command capture state shed under backpressure",
            metadata: [
                "executionId": .string(key.executionID.uuidString),
                "strato.agent.identity": .string(key.agentKey),
                "reason": .string(reason),
                "shedTotal": .stringConvertible(stateShedTotal),
            ])
    }

    private func recordOutputShedding(key: CaptureKey, droppedBytes: Int) {
        guard droppedBytes > 0 else { return }
        outputShedTotal += 1
        guard outputShedTotal == 1 || outputShedTotal.isMultiple(of: 100) else { return }
        app.logger.warning(
            "VM command captured output shed under backpressure",
            metadata: [
                "executionId": .string(key.executionID.uuidString),
                "strato.agent.identity": .string(key.agentKey),
                "droppedBytes": .stringConvertible(droppedBytes),
                "shedTotal": .stringConvertible(outputShedTotal),
            ])
    }

    /// Fails a recorded command whose session the agent closed without
    /// retaining a snapshot for it, such as a start it refused. Returns false
    /// for sessions that are not recorded commands.
    func handleClosed(
        sessionId: String, fromAgentKey agentKey: String, reason: String?
    ) async -> Bool {
        guard let id = UUID(uuidString: sessionId) else { return false }
        guard app.guestExecSessionManager.getSession(sessionId: sessionId) == nil else {
            return false
        }
        let hadCapture = captures[id]?.agentKey == agentKey
        var capture =
            (hadCapture ? captures[id] : nil)
            ?? Capture(
                agentKey: agentKey,
                deadline: Date().addingTimeInterval(Self.completionBudget))
        capture.prepareForUnversionedClose()
        capture.truncated = true

        do {
            let outcome = try await persistClosed(
                id: id,
                capture: capture,
                reason: reason ?? "Guest command session closed without an exit code")
            switch outcome {
            case .persisted, .duplicate:
                captures.removeValue(forKey: id)
                return true
            case .discarded:
                if hadCapture { captures.removeValue(forKey: id) }
                return hadCapture
            }
        } catch {
            app.logger.error("Could not fail closed recorded VM command: \(error)")
            // A known recorded capture must not fall through to the
            // interactive manager. Retain it so the deadline sweep gets
            // another opportunity to persist the partial bytes.
            return hadCapture
        }
    }

    /// Apply the agent's level-triggered, authoritative snapshot for a
    /// recorded command. Terminal states are acknowledged only after their
    /// result transaction commits, after the same agent's row proves the
    /// result was already terminal, or after a successful database lookup
    /// proves the snapshot is stale and can be deliberately discarded. A
    /// failed database operation leaves the agent holding it for replay.
    func handleRecordedState(
        _ message: GuestExecRecordedStateMessage, fromAgentKey agentKey: String
    ) async -> Bool {
        do { try message.validateProtocol() } catch { return false }
        guard let id = UUID(uuidString: message.sessionID) else { return false }
        guard app.guestExecSessionManager.getSession(sessionId: message.sessionID) == nil else {
            return false
        }
        guard var capture = capture(from: message, agentKey: agentKey) else {
            app.logger.warning(
                "Received malformed recorded VM command state",
                metadata: [
                    "executionId": .string(message.sessionID),
                    "agentKey": .string(agentKey),
                    "status": .string(message.status.protocolValue),
                ])
            // The agent cannot repair an invariant violation in an immutable
            // terminal snapshot. Convert it into an explicit, truncated
            // failure so ACK still means the sole retained terminal evidence
            // reached a durable verdict. Unknown or differently owned rows are
            // deliberately discarded by the same ownership-checked claim. A
            // database failure receives no ACK and is retried by the agent.
            guard message.status.isTerminal else {
                await closeRecordedSession(
                    id: id, agentKey: agentKey,
                    reason: "recorded command reported malformed running state")
                return true
            }
            var malformedCapture = Capture(
                agentKey: agentKey,
                deadline: Date().addingTimeInterval(Self.completionBudget))
            guard message.revision >= 0 else {
                app.logger.warning(
                    "Retaining malformed recorded VM command terminal state with a negative revision",
                    metadata: [
                        "executionId": .string(id.uuidString),
                        "agentKey": .string(agentKey),
                        "revision": .stringConvertible(message.revision),
                    ])
                return true
            }
            malformedCapture.authoritativeRevision = message.revision
            malformedCapture.revisionPolicy = .authoritative(message.revision)
            malformedCapture.truncated = true
            do {
                let outcome = try await persistClosed(
                    id: id,
                    capture: malformedCapture,
                    reason:
                        "Recorded guest command reported a malformed terminal state; the command may have partially run"
                )
                if outcome == .discarded {
                    app.logger.warning(
                        "Discarded malformed recorded VM command terminal state for an unknown or differently owned execution",
                        metadata: [
                            "executionId": .string(id.uuidString),
                            "agentKey": .string(agentKey),
                        ])
                }
                removeCaptureUnlessNewer(id: id, than: message.revision)
                await acknowledgeRecordedSession(id: id, agentKey: agentKey)
            } catch {
                app.logger.warning(
                    "Could not persist malformed recorded VM command terminal state; awaiting replay",
                    metadata: [
                        "executionId": .string(id.uuidString),
                        "agentKey": .string(agentKey),
                        "error": .string(error.localizedDescription),
                    ])
            }
            return true
        }

        switch message.status {
        case .running:
            do {
                switch try await classifyRunningSnapshot(
                    id: id, agentKey: agentKey, capture: capture)
                {
                case .unknown:
                    removeCaptureUnlessNewer(id: id, than: message.revision)
                    await closeRecordedSession(
                        id: id, agentKey: agentKey,
                        reason: "recorded command is unknown to the control plane")
                    return true
                case .terminal:
                    removeCaptureUnlessNewer(id: id, than: message.revision)
                    await closeRecordedSession(
                        id: id, agentKey: agentKey,
                        reason: "recorded command is already terminal")
                    return true
                case .pending(let deadline, let acceptsSnapshot):
                    guard acceptsSnapshot else { return true }
                    capture.deadline = deadline
                    storeNewerAuthoritativeCapture(capture, id: id)
                }
            } catch {
                let stored = storeNewerAuthoritativeCapture(capture, id: id)
                app.logger.warning(
                    "Could not classify running recorded VM command; retrying",
                    metadata: [
                        "executionId": .string(id.uuidString),
                        "agentKey": .string(agentKey),
                        "error": .string(error.localizedDescription),
                    ])
                if stored {
                    Task { [weak self] in
                        await self?.retryRunningClassification(id: id, agentKey: agentKey)
                    }
                }
            }
            return true

        case .exited:
            guard message.hasExitCode else { return true }
            let exitCode = Int(message.exitCode)
            do {
                let outcome = try await complete(
                    id: id, capture: capture, exitCode: exitCode)
                if outcome == .discarded {
                    app.logger.warning(
                        "Discarded recorded VM command exit for an unknown or differently owned execution",
                        metadata: [
                            "executionId": .string(id.uuidString),
                            "agentKey": .string(agentKey),
                        ])
                }
                removeCaptureUnlessNewer(id: id, than: message.revision)
                await acknowledgeRecordedSession(id: id, agentKey: agentKey)
            } catch {
                app.logger.warning(
                    "Could not persist recorded VM command exit; awaiting replay",
                    metadata: [
                        "executionId": .string(id.uuidString),
                        "agentKey": .string(agentKey),
                        "error": .string(error.localizedDescription),
                    ])
            }
            return true

        case .closed:
            capture.truncated = true
            do {
                let outcome = try await persistClosed(
                    id: id, capture: capture,
                    reason: message.hasReason ? message.reason : "Guest command session closed without an exit code")
                if outcome == .discarded {
                    app.logger.warning(
                        "Discarded recorded VM command close for an unknown or differently owned execution",
                        metadata: [
                            "executionId": .string(id.uuidString),
                            "agentKey": .string(agentKey),
                        ])
                }
                removeCaptureUnlessNewer(id: id, than: message.revision)
                await acknowledgeRecordedSession(id: id, agentKey: agentKey)
            } catch {
                app.logger.warning(
                    "Could not persist closed recorded VM command; awaiting replay",
                    metadata: [
                        "executionId": .string(id.uuidString),
                        "agentKey": .string(agentKey),
                        "error": .string(error.localizedDescription),
                    ])
            }
            return true
        case .unspecified, .UNRECOGNIZED:
            return false
        }
    }

    func markDispatchFailed(id: UUID, reason: String) async {
        do {
            try await fail(id: id, reason: reason)
        } catch {
            app.logger.error("Could not persist VM command dispatch failure: \(error)")
        }
    }

    /// Every replica may run this pass. The conditional UPDATE is the claim,
    /// so a command crosses pending -> failed exactly once without a Valkey
    /// sweep lock.
    func sweepStuck(at instant: ClusterInstant) async {
        let now = instant.date
        let expiredCaptures = captures.filter { $0.value.deadline <= now }
        guard app.db is any SQLDatabase else { return }
        do {
            let (transitions, evictableCaptureIDs) = try await app.db.transaction { db in
                guard let sql = db as? any SQLDatabase else {
                    throw Abort(.internalServerError)
                }
                let timedOut = try await sql.raw(
                    """
                    UPDATE vm_command_executions
                    SET status = 'failed',
                        error = \(bind: Self.timeoutReason),
                        timed_out_by_sweeper = TRUE,
                        completed_at = \(bind: now)
                    WHERE status = 'pending' AND deadline <= \(bind: now)
                    RETURNING id, agent_key, completed_at
                    """
                ).all(decoding: TimedOut.self)
                let newlyTimedOut = Dictionary(
                    uniqueKeysWithValues: timedOut.map { ($0.id, $0.agentKey) })
                // A running authoritative snapshot may have been persisted by
                // another replica, so do not rely on this actor still holding
                // its Capture to identify incomplete output. Mark every
                // durable partial result claimed by this sweep in the same
                // transaction as the execution failure.
                for execution in timedOut {
                    try await sql.raw(
                        """
                        UPDATE vm_command_payloads
                        SET truncated = TRUE
                        WHERE execution_id = \(bind: execution.id)
                          AND stdout IS NOT NULL
                          AND stderr IS NOT NULL
                          AND exit_code IS NULL
                        """
                    ).run()
                }
                var evictableCaptureIDs: Set<UUID> = []
                for (id, originalCapture) in expiredCaptures {
                    var capture = originalCapture
                    let ownsTimedOutRow: Bool
                    if let timedOutAgentKey = newlyTimedOut[id] {
                        ownsTimedOutRow = timedOutAgentKey == capture.agentKey
                    } else {
                        let execution = try await VMCommandExecution.query(on: db)
                            .filter(\.$id == id)
                            .filter(\.$agentKey == capture.agentKey)
                            .first()
                        ownsTimedOutRow =
                            execution?.status == .failed
                            && execution?.timedOutBySweeper == true
                    }
                    guard ownsTimedOutRow else { continue }
                    evictableCaptureIDs.insert(id)
                    capture.truncated = true
                    _ = try await self.recordPayload(
                        id: id, capture: capture, exitCode: nil, on: db)
                }
                var transitions: [TimedOutTransition] = []
                transitions.reserveCapacity(timedOut.count)
                for execution in timedOut {
                    transitions.append(
                        TimedOutTransition(
                            id: execution.id,
                            agentKey: execution.agentKey,
                            context: try await Self.auditContext(id: execution.id, on: db),
                            timestamp: execution.completedAt))
                }
                return (transitions, evictableCaptureIDs)
            }

            // Also bound actor-local memory if a database state transition
            // raced a suspended classification query and therefore did not
            // return this id from the conditional update above. Wait until the
            // transaction commits so every newly timed-out capture is flushed
            // before eviction.
            for (id, expiredCapture) in expiredCaptures where evictableCaptureIDs.contains(id) {
                if captures[id]?.mutationToken == expiredCapture.mutationToken {
                    captures.removeValue(forKey: id)
                }
            }
            for transition in transitions {
                let record = VMGuestExecutionAudit.makeCommandCompletedRecord(
                    transition.context,
                    outcome: .timedOut,
                    reason: Self.timeoutReason,
                    timestamp: transition.timestamp)
                await app.audit.recordFailOpen(record)
                try? await sendEnvelope(
                    MessageEnvelope(
                        message: GuestExecCloseMessage(
                            sessionId: transition.id.uuidString, reason: Self.timeoutReason)),
                    transition.agentKey)
            }
        } catch {
            app.logger.error("Stuck VM command sweep failed: \(error)")
        }
    }

    private func complete(
        id: UUID, capture: Capture, exitCode: Int
    ) async throws -> PersistenceOutcome {
        try await beforePersistResult?()
        do {
            let persistence = try await app.db.transaction { db in
                guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
                guard
                    let candidate = try await sql.raw(
                        """
                        SELECT status, timed_out_by_sweeper
                        FROM vm_command_executions
                        WHERE id = \(bind: id) AND agent_key = \(bind: capture.agentKey)
                        FOR UPDATE
                        """
                    ).first(decoding: CompletionCandidate.self)
                else {
                    return CompletionPersistence(outcome: .discarded, transition: nil)
                }

                // A newer terminal snapshot may replace the payload after the
                // status already reached succeeded, but it must not append a
                // second completion audit fact.
                if candidate.status == "succeeded" {
                    guard
                        try await self.recordPayload(
                            id: id, capture: capture, exitCode: exitCode, on: db)
                    else { throw StalePayloadWrite() }
                    return CompletionPersistence(outcome: .duplicate, transition: nil)
                }

                let correctsTimeout =
                    candidate.status == "failed" && candidate.timedOutBySweeper
                guard candidate.status == "pending" || correctsTimeout else {
                    return CompletionPersistence(outcome: .discarded, transition: nil)
                }

                let claimed = try await sql.raw(
                    """
                    UPDATE vm_command_executions
                    SET status = 'succeeded', error = NULL, completed_at = clock_timestamp()
                    WHERE id = \(bind: id)
                      AND agent_key = \(bind: capture.agentKey)
                      AND (
                        status = 'pending'
                        OR (status = 'failed' AND timed_out_by_sweeper = TRUE)
                      )
                    RETURNING id, completed_at
                    """
                ).all(decoding: TimestampedClaim.self)
                guard let claim = claimed.first else {
                    return CompletionPersistence(outcome: .discarded, transition: nil)
                }
                guard
                    try await self.recordPayload(
                        id: id, capture: capture, exitCode: exitCode, on: db)
                else { throw StalePayloadWrite() }
                return CompletionPersistence(
                    outcome: .persisted,
                    transition: CompletedTransition(
                        context: try await Self.auditContext(id: id, on: db),
                        correctsTimeout: correctsTimeout,
                        timestamp: claim.completedAt))
            }
            if let transition = persistence.transition {
                let record = VMGuestExecutionAudit.makeCommandCompletedRecord(
                    transition.context,
                    outcome: .exited,
                    exitCode: exitCode,
                    correctsOutcome: transition.correctsTimeout ? .timedOut : nil,
                    timestamp: transition.timestamp)
                await app.audit.recordFailOpen(record)
            }
            return persistence.outcome
        } catch is StalePayloadWrite {
            // The thrown sentinel rolled the status claim back with the stale
            // payload write. Classify against the now-current durable row so a
            // stale snapshot cannot leave `succeeded` with an older/no result.
            return try await persistenceOutcomeAfterRejectedWrite(
                id: id, agentKey: capture.agentKey)
        }
    }

    /// Classify a running snapshot and advance its durable watermark in the
    /// same transaction. Locking the execution first serializes this with
    /// terminal claims; the payload UPDATE is still a revision-checked atomic
    /// compare-and-write across replicas.
    private func classifyRunningSnapshot(
        id: UUID, agentKey: String, capture: Capture
    ) async throws -> RunningClassification {
        guard case .authoritative(let revision) = capture.revisionPolicy else {
            return .unknown
        }
        try await beforeClassifySnapshot?()
        return try await app.db.transaction { db in
            guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
            let locked = try await sql.raw(
                """
                SELECT id
                FROM vm_command_executions
                WHERE id = \(bind: id) AND agent_key = \(bind: agentKey)
                FOR UPDATE
                """
            ).all(decoding: Claimed.self)
            guard !locked.isEmpty,
                let execution = try await VMCommandExecution.query(on: db)
                    .filter(\.$id == id)
                    .filter(\.$agentKey == agentKey)
                    .first()
            else { return .unknown }
            guard execution.status == .pending else { return .terminal }
            guard let payload = try await VMCommandPayload.find(id, on: db) else {
                throw Abort(.internalServerError, reason: "VM command payload is missing")
            }

            if let currentRevision = payload.resultRevision, currentRevision >= revision {
                return .pending(
                    deadline: execution.deadline,
                    acceptsSnapshot: currentRevision == revision)
            }

            let advanced = try await sql.raw(
                """
                UPDATE vm_command_payloads
                SET stdout = \(bind: capture.stdout),
                    stderr = \(bind: capture.stderr),
                    exit_code = NULL,
                    truncated = \(bind: capture.truncated),
                    result_revision = \(bind: revision)
                WHERE execution_id = \(bind: id)
                  AND (result_revision IS NULL OR result_revision < \(bind: revision))
                RETURNING execution_id AS id
                """
            ).all(decoding: Claimed.self)
            return .pending(
                deadline: execution.deadline,
                acceptsSnapshot: !advanced.isEmpty)
        }
    }

    private func capture(
        from message: GuestExecRecordedStateMessage, agentKey: String
    ) -> Capture? {
        let fieldsAreValid: Bool
        switch message.status {
        case .running:
            fieldsAreValid = !message.hasExitCode && !message.hasReason
        case .exited:
            fieldsAreValid = message.hasExitCode && !message.hasReason
        case .closed:
            fieldsAreValid = !message.hasExitCode && message.hasReason
        case .unspecified, .UNRECOGNIZED:
            return nil
        }
        guard fieldsAreValid, message.revision >= 0, let stdout = message.rawStdout,
            let stderr = message.rawStderr
        else { return nil }

        var capture = Capture(
            agentKey: agentKey,
            deadline: Date().addingTimeInterval(Self.completionBudget))
        capture.authoritativeRevision = message.revision
        capture.revisionPolicy = .authoritative(message.revision)
        capture.append(stdout, stream: "stdout")
        capture.append(stderr, stream: "stderr")
        capture.truncated = capture.truncated || message.truncated
        return capture
    }

    private func recordPayload(
        id: UUID, capture: Capture, exitCode: Int?, on db: any Database
    ) async throws -> Bool {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        guard try await VMCommandPayload.find(id, on: db) != nil else {
            throw Abort(.internalServerError, reason: "VM command payload is missing")
        }

        let updated: [Claimed]
        switch capture.revisionPolicy {
        case .authoritative(let revision):
            updated = try await sql.raw(
                """
                UPDATE vm_command_payloads
                SET stdout = \(bind: capture.stdout),
                    stderr = \(bind: capture.stderr),
                    exit_code = \(bind: exitCode),
                    truncated = \(bind: capture.truncated),
                    result_revision = \(bind: revision)
                WHERE execution_id = \(bind: id)
                  AND (
                    result_revision IS NULL
                    OR result_revision < \(bind: revision)
                    OR (
                        result_revision = \(bind: revision)
                        AND stdout IS NULL AND stderr IS NULL
                        AND exit_code IS NULL AND truncated IS NULL
                    )
                    OR (
                        result_revision = \(bind: revision)
                        AND \(bind: capture.truncated) = TRUE
                        AND truncated IS DISTINCT FROM TRUE
                    )
                  )
                RETURNING execution_id AS id
                """
            ).all(decoding: Claimed.self)
        case .unversioned(let expectedRevision):
            // A close is valid only against the exact watermark its capture
            // was built from. `IS NOT DISTINCT FROM` gives nil the
            // required SQL-null equality without letting it match a revision.
            updated = try await sql.raw(
                """
                UPDATE vm_command_payloads
                SET stdout = \(bind: capture.stdout),
                    stderr = \(bind: capture.stderr),
                    exit_code = \(bind: exitCode),
                    truncated = \(bind: capture.truncated)
                WHERE execution_id = \(bind: id)
                  AND result_revision IS NOT DISTINCT FROM \(bind: expectedRevision)
                RETURNING execution_id AS id
                """
            ).all(decoding: Claimed.self)
        }
        return !updated.isEmpty
    }

    private func persistClosed(
        id: UUID, capture: Capture, reason: String
    ) async throws -> PersistenceOutcome {
        try await beforePersistResult?()
        do {
            let storedReason = Self.boundedStoredReason(reason)
            let persistence = try await app.db.transaction { db in
                guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
                guard
                    let candidate = try await sql.raw(
                        """
                        SELECT status, timed_out_by_sweeper
                        FROM vm_command_executions
                        WHERE id = \(bind: id) AND agent_key = \(bind: capture.agentKey)
                        FOR UPDATE
                        """
                    ).first(decoding: CompletionCandidate.self)
                else {
                    return FailurePersistence(outcome: .discarded, transition: nil)
                }
                if candidate.status == "succeeded" {
                    return FailurePersistence(outcome: .duplicate, transition: nil)
                }
                let correctsTimeout =
                    candidate.status == "failed" && candidate.timedOutBySweeper
                guard candidate.status == "pending" || correctsTimeout else {
                    return FailurePersistence(outcome: .discarded, transition: nil)
                }
                let claimed = try await sql.raw(
                    """
                    UPDATE vm_command_executions
                    SET status = 'failed',
                        error = \(bind: storedReason),
                        completed_at = clock_timestamp()
                    WHERE id = \(bind: id)
                      AND agent_key = \(bind: capture.agentKey)
                      AND (
                        status = 'pending'
                        OR (status = 'failed' AND timed_out_by_sweeper = TRUE)
                      )
                    RETURNING id, completed_at
                    """
                ).all(decoding: TimestampedClaim.self)
                guard let claim = claimed.first else {
                    return FailurePersistence(outcome: .discarded, transition: nil)
                }
                guard
                    try await self.recordPayload(
                        id: id, capture: capture, exitCode: nil, on: db)
                else { throw StalePayloadWrite() }
                return FailurePersistence(
                    outcome: .persisted,
                    transition: FailedTransition(
                        context: try await Self.auditContext(id: id, on: db),
                        correctsTimeout: correctsTimeout,
                        timestamp: claim.completedAt))
            }
            if let transition = persistence.transition {
                let record = VMGuestExecutionAudit.makeCommandCompletedRecord(
                    transition.context,
                    outcome: .failed,
                    reason: reason,
                    correctsOutcome: transition.correctsTimeout ? .timedOut : nil,
                    timestamp: transition.timestamp)
                await app.audit.recordFailOpen(record)
            }
            return persistence.outcome
        } catch is StalePayloadWrite {
            return try await persistenceOutcomeAfterRejectedWrite(
                id: id, agentKey: capture.agentKey)
        }
    }

    private func persistenceOutcomeAfterRejectedWrite(
        id: UUID, agentKey: String
    ) async throws -> PersistenceOutcome {
        guard
            let execution = try await VMCommandExecution.query(on: app.db)
                .filter(\.$id == id)
                .filter(\.$agentKey == agentKey)
                .first()
        else { return .discarded }
        return execution.status == .succeeded ? .duplicate : .discarded
    }

    private func acknowledgeRecordedSession(id: UUID, agentKey: String) async {
        do {
            try await sendEnvelope(
                MessageEnvelope(
                    message: GuestExecRecordedAckMessage(sessionId: id.uuidString)),
                agentKey)
        } catch {
            // The agent retains terminal state until this typed ACK arrives,
            // so delivery failure is recoverable on its next reconnect.
            app.logger.warning(
                "Could not acknowledge recorded VM command state",
                metadata: [
                    "executionId": .string(id.uuidString),
                    "agentKey": .string(agentKey),
                    "error": .string(error.localizedDescription),
                ])
        }
    }

    private func closeRecordedSession(id: UUID, agentKey: String, reason: String) async {
        do {
            try await sendEnvelope(
                MessageEnvelope(
                    message: GuestExecCloseMessage(
                        sessionId: id.uuidString, reason: reason)),
                agentKey)
        } catch {
            app.logger.warning(
                "Could not close stale recorded VM command session",
                metadata: [
                    "executionId": .string(id.uuidString),
                    "agentKey": .string(agentKey),
                    "error": .string(error.localizedDescription),
                ])
        }
    }

    private func retryRunningClassification(id: UUID, agentKey: String) async {
        await retryWithBackoff(
            while: { captures[id]?.agentKey == agentKey },
            message: "Could not classify running recorded VM command; retrying",
            metadata: ["executionId": .string(id.uuidString), "agentKey": .string(agentKey)]
        ) {
            guard let candidate = captures[id], candidate.agentKey == agentKey,
                candidate.authoritativeRevision != nil,
                !app.didShutdown
            else { return }
            let classification = try await classifyRunningSnapshot(
                id: id, agentKey: agentKey, capture: candidate)
            guard captures[id]?.mutationToken == candidate.mutationToken else {
                return
            }
            switch classification {
            case .unknown:
                captures.removeValue(forKey: id)
                await closeRecordedSession(
                    id: id, agentKey: agentKey,
                    reason: "recorded command is unknown to the control plane")
                return
            case .terminal:
                captures.removeValue(forKey: id)
                await closeRecordedSession(
                    id: id, agentKey: agentKey,
                    reason: "recorded command is already terminal")
                return
            case .pending(let deadline, let acceptsSnapshot):
                guard acceptsSnapshot else {
                    captures.removeValue(forKey: id)
                    return
                }
                var capture = candidate
                capture.deadline = deadline
                storeCapture(capture, id: id)
                return
            }
        }
    }

    /// Keeps retries on this actor so liveness is checked again after every sleep.
    private func retryWithBackoff(
        while isLive: () -> Bool,
        message: Logger.Message,
        metadata: Logger.Metadata,
        operation: () async throws -> Void
    ) async {
        var nextDelay = retryDelay
        while isLive(), !app.didShutdown {
            try? await Task.sleep(for: nextDelay)
            guard isLive(), !app.didShutdown else { return }
            do {
                try await operation()
                return
            } catch {
                var failureMetadata = metadata
                failureMetadata["error"] = .string(error.localizedDescription)
                app.logger.warning(message, metadata: failureMetadata)
                nextDelay = min(nextDelay + nextDelay, .seconds(30))
            }
        }
    }

    private func fail(id: UUID, reason: String) async throws {
        let storedReason = Self.boundedStoredReason(reason)
        let transition: FailedTransition? = try await app.db.transaction { db in
            guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
            let claimed = try await sql.raw(
                """
                UPDATE vm_command_executions
                SET status = 'failed',
                    error = \(bind: storedReason),
                    completed_at = clock_timestamp()
                WHERE id = \(bind: id) AND status = 'pending'
                RETURNING id, completed_at
                """
            ).all(decoding: TimestampedClaim.self)
            guard let claim = claimed.first else { return nil }
            return FailedTransition(
                context: try await Self.auditContext(id: id, on: db),
                correctsTimeout: false,
                timestamp: claim.completedAt)
        }
        guard let transition else { return }
        let record = VMGuestExecutionAudit.makeCommandCompletedRecord(
            transition.context,
            outcome: .failed,
            reason: reason,
            timestamp: transition.timestamp)
        await app.audit.recordFailOpen(record)
    }

    private static func boundedStoredReason(_ reason: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(Validate.textLength)
        for scalar in reason.unicodeScalars.prefix(Validate.textLength) {
            scalars.append(scalar)
        }
        return String(scalars)
    }

    private static func auditContext(
        id: UUID, on db: any Database
    ) async throws -> VMGuestExecutionAuditContext {
        guard let execution = try await VMCommandExecution.find(id, on: db) else {
            throw Abort(.internalServerError, reason: "VM command execution is missing")
        }
        guard let payload = try await VMCommandPayload.find(id, on: db) else {
            throw Abort(.internalServerError, reason: "VM command payload is missing")
        }
        return VMGuestExecutionAuditContext(
            vmID: execution.vmID,
            organizationID: execution.organizationID,
            userID: execution.actorID,
            username: execution.actorUsername,
            apiKeyID: execution.apiKeyID,
            sourceIP: execution.sourceIP,
            adminBypass: execution.adminBypass,
            correlationID: id.uuidString,
            argv: payload.command)
    }
}

extension Application {
    private struct VMCommandExecutionServiceKey: StorageKey, LockKey {
        typealias Value = VMCommandExecutionService
    }

    var vmCommandExecutionService: VMCommandExecutionService {
        get { lazyService(VMCommandExecutionServiceKey.self) { VMCommandExecutionService(app: self) } }
        set { setService(VMCommandExecutionServiceKey.self, to: newValue) }
    }
}

extension Request {
    var vmCommandExecutionService: VMCommandExecutionService {
        application.vmCommandExecutionService
    }
}

extension VMCommandExecution {
    /// Persist attribution/status and the exact argv in one transaction owned
    /// by the caller. Keeping argv in the cold payload preserves the audit fact
    /// without adding it to every operation poll/history row.
    func create(command: [String], on db: any Database) async throws {
        try await create(on: db)
        try await VMCommandPayload(
            executionID: try requireID(), command: command
        ).create(on: db)
    }

    func operationResponse(on db: any Database) async throws -> OperationResponse {
        let executionID = try requireID()
        let payload =
            status != .pending
            ? try await VMCommandPayload.find(executionID, on: db)
            : nil
        return try operationResponse(payload: payload)
    }

    func operationResponse(payload: VMCommandPayload?) throws -> OperationResponse {
        let executionID = try requireID()
        let result = payload.flatMap { payload -> VMCommandResultResponse? in
            guard let stdout = payload.stdout, let stderr = payload.stderr,
                let truncated = payload.truncated
            else { return nil }
            return VMCommandResultResponse(
                stdout: String(decoding: stdout, as: UTF8.self),
                stderr: String(decoding: stderr, as: UTF8.self),
                exitCode: payload.exitCode,
                truncated: truncated)
        }
        return OperationResponse(
            id: executionID,
            resourceKind: .virtualMachine,
            resourceID: vmID,
            kind: .run,
            status: status,
            error: error,
            createdAt: createdAt,
            completedAt: completedAt,
            result: result)
    }
}

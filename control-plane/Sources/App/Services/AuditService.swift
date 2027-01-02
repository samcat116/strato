import AsyncHTTPClient
import Fluent
import Foundation
import Metrics
import NIOConcurrencyHelpers
import NIOCore
import SQLKit
import Tracing
import Vapor

// MARK: - Event types

/// Well-known audit event types. Stored as strings so external backends and
/// future event sources don't require a schema change.
enum AuditEventType: String, Sendable {
    /// An API request (mutations always; reads when `AUDIT_INCLUDE_READS` is
    /// set or when the request used the system-admin bypass).
    case apiRequest = "api.request"
    case login = "auth.login"
    case loginFailed = "auth.login_failed"
    case logout = "auth.logout"
    case register = "auth.register"
    case oidcLogin = "auth.oidc_login"
    case oidcLoginFailed = "auth.oidc_login_failed"
    /// Self-service passkey enrollment/removal (`/api/users/me/passkeys`).
    /// Credential changes alter who can sign in, so they are audited
    /// alongside the login events rather than left to the generic API-request
    /// record.
    case passkeyAdded = "auth.passkey_added"
    case passkeyRemoved = "auth.passkey_removed"
    /// A role granted to a principal outside the resource's organization
    /// (issue #485). Cross-org access is allowed only via explicit bindings,
    /// and those bindings are deliberately loud: a distinct event type, so the
    /// trail can be filtered to exactly the grants that cross an org boundary.
    case crossOrgGrant = "iam.cross_org_grant"
    /// A cross-org principal's role revoked — the other half of the trail, so
    /// external access has a visible end as well as a visible start.
    case crossOrgRevoke = "iam.cross_org_revoke"
    /// A DNS zone turned on or off for clients outside the overlay. The generic
    /// record of the same request cannot say which.
    case dnsInboundEnabled = "dns.inbound_enabled"
    case dnsInboundDisabled = "dns.inbound_disabled"
    case networkAnnouncementEnabled = "network.announcement_enabled"
    case networkAnnouncementDisabled = "network.announcement_disabled"
    /// A hosting agent was given a credential naming one of its guests. Every
    /// JWT-SVID (`mint_jwt_svid`), but only the first X.509 certificate of a
    /// placement (`mint_x509_svid`): its renewals are metrics.
    case guestIdentityMinted = "identity.guest_svid_minted"
    /// A verified agent was refused one. For X.509, once until the answer changes.
    case guestIdentityRefused = "identity.guest_svid_refused"
    /// Certificates turned on or off for one VM or sandbox (STR-175).
    case guestIdentityEnabled = "identity.guest_identity_enabled"
    case guestIdentityDisabled = "identity.guest_identity_disabled"
    /// A guest that could have certificates was deleted or moved, or an
    /// administrator revoked its identity.
    case guestIdentityInvalidated = "identity.guest_identity_invalidated"
    /// An organization got its certificate authority, got another one because
    /// the key service no longer had the first, or was deleted.
    case guestSignerCreated = "identity.guest_signer_created"
    case guestSignerReplaced = "identity.guest_signer_replaced"
    case guestSignerRetired = "identity.guest_signer_retired"
    /// A durable, captured guest command was accepted for dispatch.
    case vmCommandRequested = "vm.command.requested"
    /// A durable guest command reached a terminal fact. A corrected timeout is
    /// another append-only completion event, never an edit of the first one.
    case vmCommandCompleted = "vm.command.completed"
    /// An interactive VM exec session was accepted for later WebSocket attach.
    case vmExecRequested = "vm.exec.requested"
    /// The owning agent confirmed that an interactive VM exec process started.
    case vmExecStarted = "vm.exec.started"
    /// An interactive VM exec session reached its first terminal transition.
    case vmExecEnded = "vm.exec.ended"
    /// The same three facts for a sandbox, whether a client attaches to the
    /// command or one request runs it to its end.
    case sandboxExecRequested = "sandbox.exec.requested"
    case sandboxExecStarted = "sandbox.exec.started"
    case sandboxExecEnded = "sandbox.exec.ended"
    /// An S3 access key was handed out, taken back, or reached its end.
    case objectStorageKeyCreated = "object_storage.key_created"
    case objectStorageKeyRevoked = "object_storage.key_revoked"
    case objectStorageKeyExpired = "object_storage.key_expired"
    case oidcTrustCreated = "service_account.oidc_trust_created"
    case oidcTrustDeleted = "service_account.oidc_trust_deleted"
    case oidcServiceAccountSignIn = "service_account.oidc_sign_in"
    case serviceBucketGranted = "object_storage.service_account_granted"
    case serviceBucketRevoked = "object_storage.service_account_revoked"
    case objectStorageVMAccessGranted = "object_storage.vm_access_granted"
    case objectStorageVMAccessRevoked = "object_storage.vm_access_revoked"
}

// MARK: - Record

/// The value handed to audit backends. Decoupled from the `AuditEvent` Fluent
/// model so non-database backends (Loki, webhook, log) can encode it directly.
struct AuditRecord: Content, Sendable {
    /// Stable identity generated at the producer. Every destination sees the
    /// same value on every retry, so an ambiguous acknowledgement can be
    /// replayed without creating a second logical event.
    var id: UUID = UUID()
    var eventType: String
    var timestamp: Date = Date()
    var userID: UUID?
    var username: String?
    var apiKeyID: UUID?
    var organizationID: UUID?
    var method: String?
    var path: String?
    var status: Int?
    var resourceType: String?
    var resourceID: String?
    var action: String?
    var sourceIP: String?
    var adminBypass: Bool = false
    var metadata: [String: String]?
}

extension AuditRecord {
    /// Conservative in-memory cost used by the bounded audit queue. The
    /// record retains Swift strings rather than encoded JSON, so UTF-8 payload
    /// bytes plus fixed/container overhead tracks the memory at risk without
    /// allocating another multi-megabyte encoding on the producer path.
    var estimatedQueueBytes: Int {
        var total = 512
        func add(_ value: Int) {
            total = value > Int.max - total ? Int.max : total + value
        }
        func add(_ value: String?) {
            guard let value else { return }
            add(value.utf8.count)
        }

        add(eventType)
        add(username)
        add(method)
        add(path)
        add(resourceType)
        add(resourceID)
        add(action)
        add(sourceIP)
        if let metadata {
            for (key, value) in metadata {
                add(64)
                add(key)
                add(value)
            }
        }
        return total
    }
}

// MARK: - Configuration

/// Audit-logging configuration, read from the environment (issue #39):
/// - `AUDIT_ENABLED` — master switch, default true.
/// - `AUDIT_BACKENDS` — comma-separated destinations: `database` (default),
///   `log`, `loki`, `webhook`.
/// - `AUDIT_INCLUDE_READS` — also audit GET/HEAD/OPTIONS API requests,
///   default false (admin-bypassed reads are always audited).
/// - `AUDIT_WEBHOOK_URL` — destination for the `webhook` backend.
/// - `LOKI_ENDPOINT` — shared with VM logs; used by the `loki` backend.
/// - `AUDIT_RETENTION_DAYS` — delete `audit_events` rows older than this many
///   days; unset (or non-positive) keeps events forever.
/// - `AUDIT_SYNCHRONOUS` — write events on the request path instead of
///   draining them in the background; default true only under `.testing`.
/// - `AUDIT_MAX_QUEUE_DEPTH` / `AUDIT_MAX_QUEUE_BYTES` — count and memory
///   bounds on the background queue.
/// - `AUDIT_MAX_BATCH_SIZE` / `AUDIT_MAX_BATCH_BYTES` — count and payload
///   bounds on one drained batch.
struct AuditConfig: Sendable {
    var enabled: Bool
    var backendNames: [String]
    var includeReads: Bool
    var webhookURL: String?
    var lokiEndpoint: String?
    var retentionDays: Int?
    /// Await every backend inline in `record` rather than enqueueing.
    ///
    /// The test hook from issue #694: the suites assert on `audit_events` rows
    /// (and on the external backends' effects) immediately after a request
    /// returns, so tests keep the old inline behaviour and get determinism for
    /// free. Deployments never pay for it — a mutation's latency must not
    /// depend on an audit backend's health.
    var synchronousWrites: Bool
    /// How many events may wait for the background drain before the excess is
    /// shed. A queue that grows without limit only trades a slow SIEM for an
    /// OOM.
    var maxQueueDepth: Int
    var maxQueueBytes: Int
    /// How many queued events one drain pass writes together; the `database`
    /// backend turns a batch into a single multi-row insert.
    var maxBatchSize: Int
    var maxBatchBytes: Int

    static func fromConfiguration(_ configuration: ControlPlaneConfiguration) -> AuditConfig {
        let backends =
            configuration.string(.auditBackends)?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty } ?? ["database"]
        return AuditConfig(
            enabled: configuration.bool(.auditEnabled),
            backendNames: backends,
            includeReads: configuration.bool(.auditIncludeReads),
            webhookURL: configuration.string(.auditWebhookURL),
            lokiEndpoint: configuration.string(.lokiEndpoint),
            retentionDays: configuration.optionalInt(.auditRetentionDays),
            synchronousWrites: configuration.bool(.auditSynchronous),
            maxQueueDepth: configuration.int(.auditMaxQueueDepth),
            maxQueueBytes: configuration.int(.auditMaxQueueBytes),
            maxBatchSize: configuration.int(.auditMaxBatchSize),
            maxBatchBytes: configuration.int(.auditMaxBatchBytes)
        )
    }
}

// MARK: - Backend protocol

/// A destination audit events are shipped to. Failures are values rather than
/// thrown errors: the background drain retries them without failing the request
/// that produced the event.
protocol AuditBackend: Sendable {
    var name: String { get }
    var metricDestination: Telemetry.SecurityRecordDestination { get }
    /// Return true only when this destination accepted the record.
    func write(_ record: AuditRecord) async -> Bool
    /// Ship a drained batch. The default writes them one at a time; backends
    /// with a cheaper bulk form (the database's multi-row insert) override it.
    /// The return value contains only records that still need delivery.
    func write(_ records: [AuditRecord]) async -> [AuditRecord]
}

extension AuditBackend {
    func write(_ records: [AuditRecord]) async -> [AuditRecord] {
        guard !records.isEmpty else { return [] }
        let maximumConcurrentWrites = 8
        return await withTaskGroup(of: (Int, Bool).self) { group in
            var nextIndex = 0
            var undelivered: [(Int, AuditRecord)] = []

            func submit(_ index: Int) {
                let record = records[index]
                group.addTask { (index, await write(record)) }
            }

            while nextIndex < min(maximumConcurrentWrites, records.count) {
                submit(nextIndex)
                nextIndex += 1
            }
            while let (index, delivered) = await group.next() {
                if !delivered { undelivered.append((index, records[index])) }
                if nextIndex < records.count {
                    submit(nextIndex)
                    nextIndex += 1
                }
            }
            return undelivered.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}

/// Shared encoder so every external backend ships identical JSON.
private let auditJSONEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    return encoder
}()

// MARK: - Database backend

/// Persists events as `AuditEvent` rows — the default backend, and the one the
/// query API (`/api/audit-events`) reads from.
/// Safety: `app` is immutable, and each write creates fresh Fluent models that
/// remain within that write operation; no mutable model crosses a child task.
final class DatabaseAuditBackend: AuditBackend, Sendable {
    let name = "database"
    let metricDestination = Telemetry.SecurityRecordDestination.database
    private let app: Application

    init(app: Application) {
        self.app = app
    }

    func write(_ record: AuditRecord) async -> Bool {
        await write([record]).isEmpty
    }

    /// One multi-row insert per drained batch. Fluent's collection `create`
    /// issues a single statement, so a burst of mutations costs one round trip
    /// rather than one per event.
    func write(_ records: [AuditRecord]) async -> [AuditRecord] {
        guard !records.isEmpty else { return [] }
        // `liveDB`, not `app.db`: the drain runs in a background task that
        // shutdown may have cancelled, and reading `app.db` after storage is
        // cleared force-unwraps nil (see `Application.liveDB`).
        guard let db = app.liveDB else {
            app.logger.warning(
                "Cannot persist audit events because the database is unavailable during shutdown",
                metadata: [
                    "count": .stringConvertible(records.count),
                    "eventTypes": .string(Set(records.map(\.eventType)).sorted().joined(separator: ",")),
                ])
            return records
        }
        do {
            let sql = try db.requireSQL()
            let insert = sql.insert(into: AuditEvent.schema)
                .columns(
                    "id", "event_type", "user_id", "username", "api_key_id",
                    "organization_id", "method", "path", "status", "resource_type",
                    "resource_id", "action", "source_ip", "admin_bypass", "metadata",
                    "created_at")
            for record in records {
                let metadataJSON = record.metadata.flatMap { metadata -> String? in
                    guard let data = try? JSONEncoder().encode(metadata) else { return nil }
                    return String(data: data, encoding: .utf8)
                }
                insert.values(
                    SQLBind(record.id), SQLBind(record.eventType), SQLBind(record.userID),
                    SQLBind(record.username), SQLBind(record.apiKeyID),
                    SQLBind(record.organizationID), SQLBind(record.method), SQLBind(record.path),
                    SQLBind(record.status), SQLBind(record.resourceType), SQLBind(record.resourceID),
                    SQLBind(record.action), SQLBind(record.sourceIP), SQLBind(record.adminBypass),
                    SQLBind(metadataJSON), SQLBind(record.timestamp))
            }
            try await insert.ignoringConflicts(with: "id").run()
            return []
        } catch {
            app.logger.error(
                "Failed to persist audit events",
                metadata: [
                    "count": .stringConvertible(records.count),
                    "eventTypes": .string(Set(records.map(\.eventType)).sorted().joined(separator: ",")),
                    "error": .string(String(reflecting: error)),
                ])
            return records
        }
    }
}

// MARK: - Log backend

/// Emits each event as one structured `audit_event` log line, which flows to
/// wherever the process logs go (stdout, and OTLP/Loki when swift-otel log
/// export is enabled).
struct LogAuditBackend: AuditBackend {
    let name = "log"
    let metricDestination = Telemetry.SecurityRecordDestination.log
    let logger: Logger

    func write(_ record: AuditRecord) async -> Bool {
        var metadata: Logger.Metadata = [
            "eventID": .string(record.id.uuidString),
            "eventType": .string(record.eventType),
            // The logger's own timestamp is delivery time. Preserve producer
            // time explicitly so a log-only backend can reconstruct causal
            // order when concurrent drains deliver batches out of order.
            "timestamp": .string(String(record.timestamp.timeIntervalSince1970)),
            "adminBypass": .stringConvertible(record.adminBypass),
        ]
        if let userID = record.userID { metadata["userID"] = .string(userID.uuidString) }
        if let username = record.username { metadata["username"] = .string(username) }
        if let organizationID = record.organizationID {
            metadata["organizationID"] = .string(organizationID.uuidString)
        }
        if let apiKeyID = record.apiKeyID { metadata["apiKeyID"] = .string(apiKeyID.uuidString) }
        if let method = record.method { metadata["method"] = .string(method) }
        if let path = record.path { metadata["path"] = .string(path) }
        if let status = record.status { metadata["status"] = .stringConvertible(status) }
        if let resourceType = record.resourceType { metadata["resourceType"] = .string(resourceType) }
        if let resourceID = record.resourceID { metadata["resourceID"] = .string(resourceID) }
        if let action = record.action { metadata["action"] = .string(action) }
        if let sourceIP = record.sourceIP { metadata["sourceIP"] = .string(sourceIP) }
        if let recordMetadata = record.metadata {
            for (key, value) in recordMetadata {
                metadata["metadata.\(key)"] = .string(value)
            }
        }
        logger.info("audit_event", metadata: metadata)
        return true
    }
}

// MARK: - Loki backend

/// Ships events to the same Loki deployment that stores VM console logs,
/// under `service_name=strato-audit`. Labels stay low-cardinality (service +
/// event type); the full record is the JSON log line.
/// Safety: every field is immutable; AsyncHTTPClient owns synchronization of
/// its shared client and requests are method-local values.
final class LokiAuditBackend: AuditBackend, Sendable {
    let name = "loki"
    let metricDestination = Telemetry.SecurityRecordDestination.loki
    private let endpoint: String
    private let httpClient: HTTPClient
    private let logger: Logger

    init(endpoint: String, httpClient: HTTPClient, logger: Logger) {
        self.endpoint = endpoint
        self.httpClient = httpClient
        self.logger = logger
    }

    func write(_ record: AuditRecord) async -> Bool {
        do {
            let line = String(data: try auditJSONEncoder.encode(record), encoding: .utf8) ?? "{}"
            let push = LokiPushRequest(streams: [
                LokiStream(
                    stream: [
                        "service_name": "strato-audit",
                        "event_type": record.eventType,
                    ],
                    values: [
                        [
                            String(Int(record.timestamp.timeIntervalSince1970 * 1_000_000_000)),
                            line,
                        ]
                    ]
                )
            ])
            var request = HTTPClientRequest(url: "\(endpoint)/loki/api/v1/push")
            request.method = .POST
            request.headers.add(name: "Content-Type", value: "application/json")
            request.body = .bytes(ByteBuffer(data: try auditJSONEncoder.encode(push)))
            let response = try await httpClient.execute(request, timeout: .seconds(5))
            if response.status.code >= 400 {
                logger.error(
                    "Failed to push audit event to Loki",
                    metadata: ["status": .stringConvertible(response.status.code)])
                return false
            }
            return true
        } catch {
            logger.error("Error pushing audit event to Loki: \(error)")
            return false
        }
    }
}

// MARK: - Webhook backend

/// POSTs each event as a JSON object to an operator-supplied HTTP endpoint
/// (SIEM ingestion, custom collectors).
/// Safety: every field is immutable; AsyncHTTPClient owns synchronization of
/// its shared client and requests are method-local values.
final class WebhookAuditBackend: AuditBackend, Sendable {
    let name = "webhook"
    let metricDestination = Telemetry.SecurityRecordDestination.webhook
    private let url: String
    private let httpClient: HTTPClient
    private let logger: Logger

    init(url: String, httpClient: HTTPClient, logger: Logger) {
        self.url = url
        self.httpClient = httpClient
        self.logger = logger
    }

    func write(_ record: AuditRecord) async -> Bool {
        do {
            var request = HTTPClientRequest(url: url)
            request.method = .POST
            request.headers.add(name: "Content-Type", value: "application/json")
            request.headers.add(name: "Idempotency-Key", value: record.id.uuidString)
            request.body = .bytes(ByteBuffer(data: try auditJSONEncoder.encode(record)))
            let response = try await httpClient.execute(request, timeout: .seconds(5))
            if response.status.code >= 400 {
                logger.error(
                    "Audit webhook rejected event",
                    metadata: ["status": .stringConvertible(response.status.code)])
                return false
            }
            return true
        } catch {
            logger.error("Error delivering audit event to webhook: \(error)")
            return false
        }
    }
}

// MARK: - Background queue

/// The buffer between `record` and the backends (issue #694).
///
/// Audit writes used to be awaited on the request path: every mutation paid a
/// database insert, and with `loki`/`webhook` configured, up to two HTTP POSTs
/// with five-second timeouts — so a slow SIEM lengthened every write in the
/// deployment. Events now queue here and a single drain task ships them in
/// batches.
///
/// The queue is bounded and its overflow is counted rather than silently
/// dropped, mirroring `IAMRecordingGate`: an audit trail that sheds is a trail
/// whose gap has a number attached to it. Unlike that gate, producers never
/// wait for a slot — the whole point is that the request path does not block on
/// audit — so the backpressure valve is shedding, not queuing the caller.
actor AuditEventQueue {
    enum ShedReason: String, Equatable, Sendable {
        case countLimit = "count_limit"
        case byteLimit = "byte_limit"
        case recordTooLarge = "record_too_large"
    }

    /// What `enqueue` did with the event.
    enum EnqueueOutcome: Equatable, Sendable {
        /// Buffered. `startDrain` is true when the caller must start the drain
        /// task because no drain is running.
        case enqueued(startDrain: Bool)
        /// Dropped because the buffer is full, with the running total.
        case shed(total: Int, reason: ShedReason)
    }

    private struct QueuedRecord: Sendable {
        let record: AuditRecord
        let bytes: Int
    }

    private let maxQueueDepth: Int
    private let maxQueueBytes: Int
    private let maxBatchSize: Int
    private let maxBatchBytes: Int
    private var pending: [QueuedRecord] = []
    private var pendingBytes = 0
    private var draining = false
    private var shedTotal = 0
    /// Batches handed out by `nextBatch` and not yet reported delivered. An
    /// empty `pending` is not the same as "everything is written": the batch
    /// in the air belongs to whoever claimed it.
    private var inFlight = 0
    private var inFlightRecords = 0

    /// Ceiling on how many events one batch may carry.
    ///
    /// A batch becomes a single multi-row INSERT — Fluent's collection
    /// `create` builds one query and does not chunk — and Postgres refuses a
    /// statement with more than 65535 bind parameters. `AuditEvent` persists
    /// 16 columns, so the hard limit is ~4000 rows; 1024 keeps a wide margin
    /// (16k parameters today, still safe if the table grows to twice the
    /// columns) while being far more than any real drain needs. Without it an
    /// operator who set `AUDIT_MAX_BATCH_SIZE` into the thousands would lose
    /// *every* batch to a failing insert — an audit outage that reads like a
    /// database problem.
    static let maxSupportedBatchSize = 1024

    init(
        maxQueueDepth: Int,
        maxQueueBytes: Int = 64 * 1_024 * 1_024,
        maxBatchSize: Int,
        maxBatchBytes: Int = 8 * 1_024 * 1_024
    ) {
        self.maxQueueDepth = max(1, maxQueueDepth)
        self.maxQueueBytes = max(1, maxQueueBytes)
        self.maxBatchSize = min(max(1, maxBatchSize), Self.maxSupportedBatchSize)
        self.maxBatchBytes = max(1, maxBatchBytes)
    }

    func enqueue(_ record: AuditRecord) -> EnqueueOutcome {
        let bytes = record.estimatedQueueBytes
        let shedReason: ShedReason?
        if bytes > maxBatchBytes {
            shedReason = .recordTooLarge
        } else if pending.count >= maxQueueDepth {
            shedReason = .countLimit
        } else if bytes > maxQueueBytes - min(pendingBytes, maxQueueBytes) {
            shedReason = .byteLimit
        } else {
            shedReason = nil
        }
        if let shedReason {
            shedTotal += 1
            return .shed(total: shedTotal, reason: shedReason)
        }
        pending.append(QueuedRecord(record: record, bytes: bytes))
        pendingBytes += bytes
        guard !draining else { return .enqueued(startDrain: false) }
        draining = true
        return .enqueued(startDrain: true)
    }

    /// Take the next batch, or nil when the buffer is empty. The caller owns
    /// the batch until it reports back through `finishBatch`.
    ///
    /// The drain task passes `endDrainWhenEmpty: true`, so running dry also
    /// clears the flag that says a drain is live. Both halves happen in one
    /// actor step, so an `enqueue` racing a finishing drain either lands in
    /// that drain's batch or starts a fresh one — never neither. `flush`
    /// passes false: it borrows work from a drain that is still running and
    /// must not retire it.
    func nextBatch(endDrainWhenEmpty: Bool = true) -> [AuditRecord]? {
        guard !pending.isEmpty else {
            if endDrainWhenEmpty { draining = false }
            return nil
        }
        var batchCount = 0
        var batchBytes = 0
        for queued in pending.prefix(maxBatchSize) {
            guard queued.bytes <= maxBatchBytes - batchBytes else { break }
            batchCount += 1
            batchBytes += queued.bytes
        }
        // `enqueue` rejects a record larger than `maxBatchBytes`, so a
        // non-empty queue always contributes at least one record here.
        let queuedBatch = Array(pending.prefix(batchCount))
        pending.removeFirst(batchCount)
        pendingBytes = max(0, pendingBytes - batchBytes)
        inFlight += 1
        inFlightRecords += queuedBatch.count
        return queuedBatch.map(\.record)
    }

    /// Report a claimed batch delivered (or given up on).
    func finishBatch(recordCount: Int) {
        inFlight = max(0, inFlight - 1)
        inFlightRecords = max(0, inFlightRecords - recordCount)
    }

    /// Nothing queued and nothing in the air — the condition `flush` waits for.
    var isIdle: Bool {
        pending.isEmpty && inFlight == 0
    }

    /// Retire the drain without emptying the buffer — for a drain task that
    /// was cancelled rather than one that ran dry.
    func endDrain() {
        draining = false
    }

    /// Snapshot for tests and diagnostics.
    var stats:
        (
            queued: Int,
            queuedBytes: Int,
            inFlight: Int,
            inFlightRecords: Int,
            draining: Bool,
            shed: Int
        )
    {
        (pending.count, pendingBytes, inFlight, inFlightRecords, draining, shedTotal)
    }
}

// MARK: - Service

private struct AuditDestination: Sendable {
    let backend: any AuditBackend
    let queue: AuditEventQueue
}

/// Fans audit events out to the configured backends.
///
/// Events are buffered and shipped by a background drain task, so a mutation's
/// latency never depends on the health of a backend (issue #694). Setting
/// `AUDIT_SYNCHRONOUS` — the default under `.testing` — awaits the backends
/// inline instead, which is what lets the suites assert on the trail right
/// after a request returns.
/// Safety: configuration, backends, logger, application, and actor queue are
/// immutable; the only mutable reference, `retentionTask`, is entirely behind
/// `NIOLockedValueBox`.
final class AuditService: Sendable {
    let config: AuditConfig
    private let destinations: [AuditDestination]
    private let logger: Logger
    private let app: Application
    private let retryPolicy: SecurityRecordRetryPolicy
    private let metricsFactory: (any MetricsFactory)?
    /// The buffer feeding the background drain; unused in synchronous mode.
    let queue: AuditEventQueue

    /// The periodic retention-sweep loop, when armed. Locked because the class
    /// is shared across request handlers while boot/shutdown mutate it.
    private let retentionTask = NIOLockedValueBox<Task<Void, Never>?>(nil)

    var isEnabled: Bool {
        config.enabled && !destinations.isEmpty
    }

    /// - Parameter backends: overrides the destinations named by `config`;
    ///   the seam tests use to observe delivery without a live Loki or SIEM.
    init(
        app: Application,
        config: AuditConfig,
        backends backendOverride: [any AuditBackend]? = nil,
        retryPolicy: SecurityRecordRetryPolicy = .standard,
        metricsFactory: (any MetricsFactory)? = nil
    ) {
        self.config = config
        self.logger = app.logger
        self.app = app
        self.retryPolicy = retryPolicy
        self.metricsFactory = metricsFactory
        self.queue = AuditEventQueue(
            maxQueueDepth: config.maxQueueDepth,
            maxQueueBytes: config.maxQueueBytes,
            maxBatchSize: config.maxBatchSize,
            maxBatchBytes: config.maxBatchBytes)
        if config.maxBatchSize > AuditEventQueue.maxSupportedBatchSize {
            app.logger.warning(
                "AUDIT_MAX_BATCH_SIZE exceeds the supported ceiling; clamping",
                metadata: [
                    "requested": .stringConvertible(config.maxBatchSize),
                    "ceiling": .stringConvertible(AuditEventQueue.maxSupportedBatchSize),
                ])
        }

        var backends: [any AuditBackend] = []
        if let backendOverride {
            backends = backendOverride
        } else if config.enabled {
            for backendName in config.backendNames {
                switch backendName {
                case "database":
                    backends.append(DatabaseAuditBackend(app: app))
                case "log":
                    backends.append(LogAuditBackend(logger: app.logger))
                case "loki":
                    if let endpoint = config.lokiEndpoint {
                        backends.append(
                            LokiAuditBackend(
                                endpoint: endpoint, httpClient: app.http.client.shared,
                                logger: app.logger))
                    } else {
                        app.logger.warning(
                            "Audit backend 'loki' configured but LOKI_ENDPOINT is unset; skipping")
                    }
                case "webhook":
                    if let url = config.webhookURL {
                        backends.append(
                            WebhookAuditBackend(
                                url: url, httpClient: app.http.client.shared, logger: app.logger))
                    } else {
                        app.logger.warning(
                            "Audit backend 'webhook' configured but AUDIT_WEBHOOK_URL is unset; skipping")
                    }
                default:
                    app.logger.warning("Unknown audit backend '\(backendName)'; skipping")
                }
            }
        }
        self.destinations = backends.map { backend in
            AuditDestination(
                backend: backend,
                queue: AuditEventQueue(
                    maxQueueDepth: config.maxQueueDepth,
                    maxQueueBytes: config.maxQueueBytes,
                    maxBatchSize: config.maxBatchSize,
                    maxBatchBytes: config.maxBatchBytes))
        }
    }

    /// Record an event. Returns as soon as the event is buffered unless
    /// `AUDIT_SYNCHRONOUS` is set, in which case every backend is awaited.
    ///
    /// False if the event was dropped because the queue is full, for a producer
    /// that would otherwise not record the same fact again.
    @discardableResult
    func record(_ record: AuditRecord) async -> Bool {
        guard isEnabled else { return true }
        guard !config.synchronousWrites else {
            // This explicit compatibility/testing mode remains one inline
            // attempt: opting into synchronous delivery must not add an
            // eleven-second retry budget to an API request.
            await deliverSynchronously([record])
            return true
        }
        return await enqueue(record)
    }

    /// Record a fact whose producer must never wait on audit availability.
    ///
    /// Guest execution uses this path even when `AUDIT_SYNCHRONOUS` is set:
    /// the accepted command/session and its terminal transitions are security
    /// facts, but a database or SIEM cannot become part of starting, stopping,
    /// or correcting the guest process. Callers await only the bounded actor
    /// hop that appends to the in-memory queue; delivery remains asynchronous.
    func recordFailOpen(_ record: AuditRecord) async {
        guard isEnabled else { return }
        await enqueue(record)
    }

    @discardableResult
    private func enqueue(_ record: AuditRecord) async -> Bool {
        switch await queue.enqueue(record) {
        case .shed(let total, let reason):
            let cause: Telemetry.SecurityRecordLossCause =
                switch reason {
                case .countLimit: .queueCountLimit
                case .byteLimit: .queueByteLimit
                case .recordTooLarge: .recordTooLarge
                }
            Telemetry.securityRecordsLost(
                stream: .audit,
                cause: cause,
                destination: .all,
                factory: metricsFactory)
            // Log the first drop and then every hundredth: a saturated queue
            // is a standing condition, not an incident to repeat per event.
            if total == 1 || total % 100 == 0 {
                logger.warning(
                    "Audit events shed under backpressure",
                    metadata: [
                        "shed_total": .stringConvertible(total),
                        "reason": .string(reason.rawValue),
                        "max_queue_depth": .stringConvertible(config.maxQueueDepth),
                        "max_queue_bytes": .stringConvertible(config.maxQueueBytes),
                        "max_batch_bytes": .stringConvertible(config.maxBatchBytes),
                    ])
            }
            return false
        case .enqueued(let startDrain):
            // Tracked by the background-task registry so shutdown drains the
            // buffer before Fluent tears its pools down. The drain runs with no
            // service context: it outlives the request that happened to start
            // it and writes other requests' events too, so its inserts belong
            // in a trace of their own rather than nested under one arbitrary
            // request span.
            if startDrain {
                app.backgroundTasks.spawn { [self] in
                    await ServiceContext.$current.withValue(nil) { await drainQueue() }
                }
            }
            return true
        }
    }

    /// Fan queued events into one bounded queue per destination. A slow SIEM
    /// advances independently and cannot hold the database behind its retry
    /// schedule.
    private func drainQueue() async {
        while !Task.isCancelled, let batch = await queue.nextBatch() {
            await enqueueForDelivery(batch)
            await queue.finishBatch(recordCount: batch.count)
        }
        // Cancelled (shutdown's grace period expired) rather than run dry:
        // retire the drain explicitly, so anything enqueued afterwards starts
        // a fresh one instead of waiting on a task that is gone. What is still
        // queued is the shutdown flush's to write.
        if Task.isCancelled {
            await queue.endDrain()
        }
    }

    private func enqueueForDelivery(_ records: [AuditRecord]) async {
        guard !records.isEmpty else { return }
        for destination in destinations {
            var startDrain = false
            for record in records {
                switch await destination.queue.enqueue(record) {
                case .enqueued(let shouldStart):
                    startDrain = startDrain || shouldStart
                case .shed(let total, let reason):
                    recordDestinationShed(
                        total: total, reason: reason, backend: destination.backend)
                }
            }
            if startDrain {
                app.backgroundTasks.spawn { [self] in
                    await ServiceContext.$current.withValue(nil) {
                        await drain(destination)
                    }
                }
            }
        }
    }

    private func drain(_ destination: AuditDestination) async {
        while !Task.isCancelled, let batch = await destination.queue.nextBatch() {
            await deliver(batch, to: destination.backend)
            await destination.queue.finishBatch(recordCount: batch.count)
        }
        if Task.isCancelled {
            await destination.queue.endDrain()
        }
    }

    private func deliver(_ records: [AuditRecord], to backend: any AuditBackend) async {
        let outcome = await retrySecurityRecordDelivery(
            records, policy: retryPolicy, write: backend.write)
        guard !outcome.undelivered.isEmpty else { return }
        logger.error(
            "Audit backend exhausted delivery retries; records were lost",
            metadata: [
                "backend": .string(backend.name),
                "count": .stringConvertible(outcome.undelivered.count),
                "attempts": .stringConvertible(outcome.attempts),
            ])
        Telemetry.securityRecordsLost(
            stream: .audit,
            cause: .deliveryFailure,
            destination: backend.metricDestination,
            count: outcome.undelivered.count,
            factory: metricsFactory)
    }

    private func deliverSynchronously(_ records: [AuditRecord]) async {
        await withTaskGroup(of: Void.self) { group in
            for destination in destinations {
                group.addTask { [logger, metricsFactory] in
                    let backend = destination.backend
                    let outcome = await retrySecurityRecordDelivery(
                        records,
                        policy: SecurityRecordRetryPolicy(delays: []),
                        write: backend.write)
                    guard !outcome.undelivered.isEmpty else { return }
                    logger.error(
                        "Audit backend exhausted delivery retries; records were lost",
                        metadata: [
                            "backend": .string(backend.name),
                            "count": .stringConvertible(outcome.undelivered.count),
                            "attempts": .stringConvertible(outcome.attempts),
                        ])
                    Telemetry.securityRecordsLost(
                        stream: .audit,
                        cause: .deliveryFailure,
                        destination: backend.metricDestination,
                        count: outcome.undelivered.count,
                        factory: metricsFactory)
                }
            }
        }
    }

    private func recordDestinationShed(
        total: Int, reason: AuditEventQueue.ShedReason, backend: any AuditBackend
    ) {
        let cause: Telemetry.SecurityRecordLossCause =
            switch reason {
            case .countLimit: .queueCountLimit
            case .byteLimit: .queueByteLimit
            case .recordTooLarge: .recordTooLarge
            }
        Telemetry.securityRecordsLost(
            stream: .audit,
            cause: cause,
            destination: backend.metricDestination,
            factory: metricsFactory)
        if total == 1 || total % 100 == 0 {
            logger.warning(
                "Audit destination shed events under backpressure",
                metadata: [
                    "backend": .string(backend.name),
                    "shed_total": .stringConvertible(total),
                    "reason": .string(reason.rawValue),
                ])
        }
    }

    /// Write everything queued and return once the queue is idle. The
    /// determinism hook for tests that run with background delivery on, and the
    /// shutdown drain that guarantees a graceful stop loses no events.
    ///
    /// "Idle" means more than an empty buffer: a drain task that already
    /// claimed a batch is still delivering it, and returning while that batch
    /// is in the air would hand callers the same false "everything is written"
    /// an empty queue used to imply. So this writes what it can claim and then
    /// waits out anyone else's batch, polling as `BackgroundTaskRegistry.drain`
    /// does. Bounded by `timeout`, so a wedged backend cannot stall shutdown.
    func flush(
        waitingUpTo timeout: Duration = .seconds(10),
        recordIncompleteShutdownLoss: Bool = false
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if let batch = await queue.nextBatch(endDrainWhenEmpty: false) {
                await enqueueForDelivery(batch)
                await queue.finishBatch(recordCount: batch.count)
                continue
            }
            // Establish that no source drain still owns a batch before
            // checking the destinations. Otherwise that drain can fan out
            // after the destination check and make this flush return while a
            // destination has newly pending work.
            if await queue.isIdle {
                var destinationsIdle = true
                for destination in destinations where !(await destination.queue.isIdle) {
                    destinationsIdle = false
                    break
                }
                if destinationsIdle { return }
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let sourceRemaining = await queue.stats
        var destinationRemaining: [(any AuditBackend, queued: Int, inFlight: Int)] = []
        for destination in destinations {
            let stats = await destination.queue.stats
            if stats.queued > 0 || stats.inFlight > 0 {
                destinationRemaining.append(
                    (destination.backend, stats.queued, stats.inFlightRecords))
            }
        }
        if sourceRemaining.queued > 0 || sourceRemaining.inFlight > 0
            || !destinationRemaining.isEmpty
        {
            if recordIncompleteShutdownLoss {
                let sourceCount = sourceRemaining.queued + sourceRemaining.inFlightRecords
                if sourceCount > 0 {
                    Telemetry.securityRecordsLost(
                        stream: .audit,
                        cause: .incompleteShutdown,
                        destination: .all,
                        count: sourceCount,
                        factory: metricsFactory)
                }
                for (backend, queued, inFlight) in destinationRemaining {
                    Telemetry.securityRecordsLost(
                        stream: .audit,
                        cause: .incompleteShutdown,
                        destination: backend.metricDestination,
                        count: queued + inFlight,
                        factory: metricsFactory)
                }
            }
            logger.warning(
                "Audit flush timed out with events still pending delivery",
                metadata: [
                    "queued": .stringConvertible(sourceRemaining.queued),
                    "queued_bytes": .stringConvertible(sourceRemaining.queuedBytes),
                    "in_flight_batches": .stringConvertible(sourceRemaining.inFlight),
                    "destination_pending": .stringConvertible(
                        destinationRemaining.reduce(0) { $0 + $1.queued + $1.inFlight }),
                ])
        }
    }

    func destinationStats(named name: String) async -> (queued: Int, inFlight: Int)? {
        guard let destination = destinations.first(where: { $0.backend.name == name }) else {
            return nil
        }
        let stats = await destination.queue.stats
        return (stats.queued, stats.inFlight)
    }

    // MARK: Retention sweep

    /// How often the retention sweep runs. Retention granularity is whole
    /// days, so hourly passes are plenty.
    static let retentionSweepIntervalSeconds = 3600

    /// Sweep-lock TTL: slightly under the interval so the current holder's
    /// next tick can reacquire, while any other replica's tick inside the
    /// same window is excluded.
    static let retentionSweepLockTTLSeconds = 3300

    /// The effective retention window, or nil when retention is off. Only a
    /// positive `AUDIT_RETENTION_DAYS` enables pruning.
    var retentionDays: Int? {
        guard let days = config.retentionDays, days > 0 else { return nil }
        return days
    }

    /// Arm the periodic retention sweep. Called once from the boot lifecycle;
    /// a no-op when retention is off. The first pass runs immediately so
    /// short-lived and freshly restarted processes still prune.
    func startRetentionSweep() {
        guard let days = retentionDays else {
            if let raw = config.retentionDays, raw <= 0 {
                logger.warning(
                    "Ignoring non-positive AUDIT_RETENTION_DAYS; audit events are kept forever",
                    metadata: ["value": .stringConvertible(raw)])
            }
            return
        }
        retentionTask.withLockedValue { task in
            guard task == nil else { return }
            logger.info(
                "Audit retention enabled; events older than \(days) day(s) will be pruned")
            task = Task { [weak self] in
                while !Task.isCancelled {
                    await withBackgroundSpan("audit retention") { await self?.sweepExpiredEvents() }
                    do {
                        try await Task.sleep(for: .seconds(Self.retentionSweepIntervalSeconds))
                    } catch {
                        break  // cancelled
                    }
                }
            }
        }
    }

    /// Cancel the retention sweep. Called from the application's shutdown
    /// lifecycle so the periodic database delete never outlives the
    /// application (the same hazard as the AgentService heartbeat loop).
    func shutdown() {
        retentionTask.withLockedValue { task in
            task?.cancel()
            task = nil
        }
    }

    /// One pass of the retention sweep: delete `audit_events` rows older than
    /// the configured window. Internal rather than private so tests can drive
    /// a pass directly.
    func sweepExpiredEvents() async {
        guard let days = retentionDays else { return }

        // Cluster-singleton: with multiple replicas, only one may prune per interval.
        guard
            await app.coordination.acquireSweepLock(
                "audit_retention", ttlSeconds: Self.retentionSweepLockTTLSeconds)
        else {
            logger.debug("Skipping audit retention sweep; lock held by another control-plane instance")
            return
        }

        guard let db = app.liveDB else { return }

        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        do {
            // Count first so the deletion is observable; the extra query is
            // cheap against the created_at index and a row slipping between
            // the two only misstates the log line, not the data.
            let expired = try await AuditEvent.query(on: db)
                .filter(\.$createdAt < cutoff)
                .count()
            guard expired > 0 else { return }

            try await AuditEvent.query(on: db)
                .filter(\.$createdAt < cutoff)
                .delete()

            logger.info(
                "Audit retention sweep pruned expired events",
                metadata: [
                    "deleted": .stringConvertible(expired),
                    "retentionDays": .stringConvertible(days),
                ])
        } catch {
            logger.error("Audit retention sweep failed: \(error)")
        }
    }
}

// MARK: - Application / Request accessors

extension Application {
    private struct AuditServiceKey: StorageKey, LockKey {
        typealias Value = AuditService
    }

    var audit: AuditService {
        get {
            lazyService(AuditServiceKey.self) {
                AuditService(app: self, config: .fromConfiguration(controlPlaneConfiguration))
            }
        }
        set {
            setService(AuditServiceKey.self, to: newValue)
        }
    }

    /// The audit service if something already created it. Shutdown must not
    /// instantiate the service just to shut it down.
    var auditServiceIfCreated: AuditService? {
        storage[AuditServiceKey.self]
    }
}

/// Arms the audit retention sweep at boot (a no-op unless
/// `AUDIT_RETENTION_DAYS` is set) and cancels it at shutdown so the periodic
/// database delete never outlives the application.
struct AuditRetentionLifecycleHandler: LifecycleHandler {
    func didBootAsync(_ application: Application) async throws {
        application.audit.startRetentionSweep()
    }

    func shutdownAsync(_ application: Application) async {
        guard let audit = application.auditServiceIfCreated else { return }
        // Write out whatever is still queued before Fluent's pools close. The
        // drain task is tracked by the background-task registry, but that
        // registry's own drain is bounded and runs from a different lifecycle
        // handler, so a graceful stop does not rely on the two orderings: an
        // explicit flush here leaves nothing behind either way. The budget is
        // the external backends' own request timeout — long enough for one
        // in-flight POST to land, short enough that a wedged SIEM cannot hold
        // the process open.
        await audit.flush(
            waitingUpTo: .seconds(5), recordIncompleteShutdownLoss: true)
        audit.shutdown()
    }
}

extension Request {
    var audit: AuditService {
        application.audit
    }

    /// Best-effort client IP for the audit trail.
    ///
    /// Resolved through the shared `ProxyTrustConfig`, which counts in from the
    /// *right* of `X-Forwarded-For`: hops further left are client-supplied, so
    /// taking the raw (leftmost) value let a client forge the `sourceIP` of its
    /// own audit events — including failed-auth and admin-bypass events —
    /// defeating attribution. Using the shared resolver rather than a local
    /// right-anchored read also keeps audit consistent with the rate limiter in
    /// multi-hop topologies (the supported HTTPS compose stack runs two proxies,
    /// where an unconditional rightmost read would record the inner proxy's
    /// address for every request).
    var auditClientIP: String? {
        trustedClientIP
    }

    /// Record an authentication-flow audit event (login, logout, registration,
    /// OIDC). Called explicitly from the auth handlers — these flows live under
    /// public `/auth` paths, which `AuditMiddleware` does not cover.
    func recordAuthEvent(
        _ type: AuditEventType,
        user: User? = nil,
        organizationID: UUID? = nil,
        metadata: [String: String]? = nil
    ) async {
        await audit.record(
            AuditRecord(
                eventType: type.rawValue,
                userID: user?.id,
                username: user?.username,
                apiKeyID: apiKey?.id,
                organizationID: organizationID ?? user?.currentOrganizationId,
                method: method.rawValue,
                path: url.path,
                sourceIP: auditClientIP,
                metadata: metadata
            ))
    }
}

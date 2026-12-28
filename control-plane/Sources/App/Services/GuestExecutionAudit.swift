import Fluent
import Foundation
import StratoShared
import Vapor

/// The kind of guest an execution ran in, spelled as audit `resourceType`.
enum GuestExecutionResource: String, Codable, Sendable {
    case virtualMachine = "vms"
    case sandbox = "sandboxes"
}

/// Attribution retained from the request that accepted a guest execution.
/// Durable commands persist these fields on `VMCommandExecution`; interactive
/// sessions carry the same value through their in-memory lifecycle, with the
/// credential of whoever attached.
///
/// The deliberately narrow shape is also the privacy boundary: environment,
/// working directory, terminal input/output, and wire frames cannot enter an
/// audit record through this context.
struct GuestExecutionAuditContext: Codable, Sendable {
    let resource: GuestExecutionResource
    let resourceID: UUID
    let organizationID: UUID?
    let userID: UUID?
    let username: String?
    private(set) var apiKeyID: UUID?
    private(set) var sourceIP: String?
    private(set) var adminBypass: Bool
    /// Names a machine caller. Empty for a person.
    let actorMetadata: [String: String]
    let correlationID: String
    let argv: [String]
    /// The same id again for a VM, under the name it had when only VMs were
    /// audited. Replicas share sessions that nobody has attached yet, and during
    /// an update the other one can be older.
    private let vmID: UUID?

    init(
        resource: GuestExecutionResource = .virtualMachine,
        resourceID: UUID,
        organizationID: UUID? = nil,
        userID: UUID? = nil,
        username: String? = nil,
        apiKeyID: UUID? = nil,
        sourceIP: String? = nil,
        adminBypass: Bool = false,
        actorMetadata: [String: String] = [:],
        correlationID: String,
        argv: [String]
    ) {
        self.resource = resource
        self.resourceID = resourceID
        self.organizationID = organizationID
        self.userID = userID
        self.username = username
        self.apiKeyID = apiKeyID
        self.sourceIP = sourceIP
        self.adminBypass = adminBypass
        self.actorMetadata = actorMetadata
        self.correlationID = correlationID
        self.argv = argv
        vmID = resource == .virtualMachine ? resourceID : nil
    }

    /// The same execution as started by `request`. A session can be attached
    /// with another credential of the user than the one that minted it, and
    /// that one starts the command and sends its input.
    func attached(by request: Request) -> Self {
        var context = self
        context.apiKeyID = request.apiKey?.id
        context.sourceIP = request.auditClientIP
        // Attaching is authorized on its own.
        context.adminBypass = request.adminBypassUsed
        return context
    }
}

extension GuestExecutionAuditContext {
    /// An older replica writes `vmID` and neither `resource` nor `resourceID`.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let vmID = try values.decodeIfPresent(UUID.self, forKey: .vmID)
        self.init(
            resource: try vmID.map { _ in .virtualMachine }
                ?? values.decode(GuestExecutionResource.self, forKey: .resource),
            resourceID: try vmID ?? values.decode(UUID.self, forKey: .resourceID),
            organizationID: try values.decodeIfPresent(UUID.self, forKey: .organizationID),
            userID: try values.decodeIfPresent(UUID.self, forKey: .userID),
            username: try values.decodeIfPresent(String.self, forKey: .username),
            apiKeyID: try values.decodeIfPresent(UUID.self, forKey: .apiKeyID),
            sourceIP: try values.decodeIfPresent(String.self, forKey: .sourceIP),
            adminBypass: try values.decode(Bool.self, forKey: .adminBypass),
            actorMetadata: try values.decodeIfPresent([String: String].self, forKey: .actorMetadata) ?? [:],
            correlationID: try values.decode(String.self, forKey: .correlationID),
            argv: try values.decode([String].self, forKey: .argv))
    }
}

/// Constructs and records the approved STR-84 event vocabulary.
///
/// Callers own execution state transitions. This component owns only canonical
/// event names, metadata encoding, privacy bounds, and fail-open delivery through
/// `AuditService`.
enum GuestExecutionAudit {
    enum CommandOutcome: String, Sendable {
        case exited
        case failed
        case timedOut = "timed_out"
    }

    enum ExecEndOutcome: String, Sendable {
        case exited
        case refused
        case timedOut = "timed_out"
        case disconnected
        case terminated
    }

    /// Unicode-scalar ceiling, matching the repository's persisted-text bounds.
    /// `String.count` is not a bound because one grapheme may contain an
    /// arbitrary number of combining scalars.
    static let maxReasonCharacters = 1_024
    private static let maxReasonInputScalars = maxReasonCharacters * 4

    /// Build the request-owned context without making an audit-only database
    /// lookup part of execution acceptance. Authorization has already
    /// resolved and cached the resource's project-to-organization chain; a
    /// missing/truncated cache entry leaves `organizationID` absent while every
    /// other attribution field still lands.
    static func makeContext(
        resource: GuestExecutionResource = .virtualMachine,
        resourceID: UUID,
        projectID: UUID,
        correlationID: String,
        argv: [String],
        on request: Request
    ) async -> GuestExecutionAuditContext {
        let projectNode = IAMNode(type: .project, id: projectID)
        let organizationID = request.iamCache.chain(of: projectNode)?.chain.first {
            $0.type == .organization
        }?.id

        if organizationID == nil {
            request.logger.warning(
                "The organization was absent from the authorization cache for guest execution audit",
                metadata: [
                    LogMetadata.guestResourceIDKey(for: resource == .sandbox ? .sandbox : .virtualMachine): .string(
                        resourceID.uuidString),
                    "strato.project.id": .string(projectID.uuidString),
                ])
        }

        return GuestExecutionAuditContext(
            resource: resource,
            resourceID: resourceID,
            organizationID: organizationID,
            userID: request.actingUserID,
            username: request.auditUsername,
            apiKeyID: request.apiKey?.id,
            sourceIP: request.auditClientIP,
            adminBypass: request.adminBypassUsed,
            actorMetadata: await request.auditActorMetadata(),
            correlationID: correlationID,
            argv: argv)
    }

    /// Accepted-only request fact. Authorization and validation refusals remain
    /// in the generic `api.request` trail, which surrounds authorization.
    static func makeCommandRequestedRecord(
        _ context: GuestExecutionAuditContext
    ) -> AuditRecord {
        makeRecord(
            .vmCommandRequested,
            context: context,
            action: "vm:runCommand",
            method: "POST",
            path: "/api/vms/\(context.resourceID.uuidString)/actions/run",
            status: 202,
            metadata: metadata(context: context, outcome: "accepted", phase: "requested"))
    }

    static func makeCommandCompletedRecord(
        _ context: GuestExecutionAuditContext,
        outcome: CommandOutcome,
        exitCode: Int? = nil,
        reason: String? = nil,
        correctsOutcome: CommandOutcome? = nil,
        timestamp: Date = Date()
    ) -> AuditRecord {
        makeRecord(
            .vmCommandCompleted,
            context: context,
            action: "vm:runCommand",
            timestamp: timestamp,
            metadata: metadata(
                context: context,
                outcome: outcome.rawValue,
                phase: "completed",
                exitCode: exitCode,
                reason: reason,
                correctsOutcome: correctsOutcome?.rawValue))
    }

    /// Accepted-only fact. A WebSocket attach does not create another request
    /// event; its agent-confirmed lifecycle begins at `*.exec.started`.
    ///
    /// - Parameter route: `exec`, or `exec/run` for a run to completion.
    static func makeExecRequestedRecord(
        _ context: GuestExecutionAuditContext, route: String = "exec"
    ) -> AuditRecord {
        makeRecord(
            context.resource == .sandbox ? .sandboxExecRequested : .vmExecRequested,
            context: context,
            action: execAction(context),
            method: "POST",
            path: "/api/\(context.resource.rawValue)/\(context.resourceID.uuidString)/\(route)",
            // A run is answered when it ends, so its status isn't known yet.
            status: route == "exec" ? 201 : nil,
            metadata: metadata(context: context, outcome: "accepted", phase: "requested"))
    }

    static func makeExecStartedRecord(
        _ context: GuestExecutionAuditContext,
        timestamp: Date = Date()
    ) -> AuditRecord {
        makeRecord(
            context.resource == .sandbox ? .sandboxExecStarted : .vmExecStarted,
            context: context,
            action: execAction(context),
            timestamp: timestamp,
            metadata: metadata(context: context, outcome: "started", phase: "started"))
    }

    static func makeExecEndedRecord(
        _ context: GuestExecutionAuditContext,
        outcome: ExecEndOutcome,
        exitCode: Int? = nil,
        reason: String? = nil,
        timestamp: Date = Date()
    ) -> AuditRecord {
        makeRecord(
            context.resource == .sandbox ? .sandboxExecEnded : .vmExecEnded,
            context: context,
            action: execAction(context),
            timestamp: timestamp,
            metadata: metadata(
                context: context,
                outcome: outcome.rawValue,
                phase: "ended",
                exitCode: exitCode,
                reason: reason))
    }

    private static func execAction(_ context: GuestExecutionAuditContext) -> String {
        context.resource == .sandbox ? "sandbox:exec" : "vm:exec"
    }

    private static func makeRecord(
        _ type: AuditEventType,
        context: GuestExecutionAuditContext,
        action: String,
        method: String? = nil,
        path: String? = nil,
        status: Int? = nil,
        timestamp: Date = Date(),
        metadata: [String: String]
    ) -> AuditRecord {
        AuditRecord(
            eventType: type.rawValue,
            timestamp: timestamp,
            userID: context.userID,
            username: context.username,
            apiKeyID: context.apiKeyID,
            organizationID: context.organizationID,
            method: method,
            path: path,
            status: status,
            resourceType: context.resource.rawValue,
            resourceID: context.resourceID.uuidString,
            action: action,
            sourceIP: context.sourceIP,
            adminBypass: context.adminBypass,
            metadata: metadata)
    }

    private static func metadata(
        context: GuestExecutionAuditContext,
        outcome: String,
        phase: String,
        exitCode: Int? = nil,
        reason: String? = nil,
        correctsOutcome: String? = nil
    ) -> [String: String] {
        var metadata = [
            "argv": encodedArgv(context.argv),
            "correlationID": context.correlationID,
            "outcome": outcome,
            "phase": phase,
        ]
        if let exitCode {
            metadata["exitCode"] = String(exitCode)
        }
        if let reason, let bounded = boundedReason(reason) {
            metadata["reason"] = bounded
        }
        if let correctsOutcome {
            metadata["correctsOutcome"] = correctsOutcome
        }
        return metadata.merging(context.actorMetadata) { own, _ in own }
    }

    private static func encodedArgv(_ argv: [String]) -> String {
        // JSONEncoder cannot fail for an array whose only element type is
        // String. Accepted events must retain the exact argv, not replace a
        // large but valid command with a lossy marker.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try! encoder.encode(argv)
        return String(decoding: data, as: UTF8.self)
    }

    private static func boundedReason(_ reason: String) -> String? {
        var normalized = String.UnicodeScalarView()
        var normalizedCount = 0
        var needsSeparator = false

        // Normalize while retaining only bounded input and output. Building a
        // complete normalized copy before truncation would let an untrusted
        // agent reason amplify memory on the fail-open producer path.
        for scalar in reason.unicodeScalars.prefix(maxReasonInputScalars) {
            if scalar.properties.isWhitespace {
                needsSeparator = normalizedCount > 0
                continue
            }

            if needsSeparator && normalizedCount + 1 < maxReasonCharacters {
                normalized.append(" ")
                normalizedCount += 1
            }
            needsSeparator = false

            guard normalizedCount < maxReasonCharacters else { break }
            normalized.append(scalar)
            normalizedCount += 1
        }

        guard normalizedCount > 0 else { return nil }
        return String(normalized)
    }
}

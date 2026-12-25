import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// One image artifact's bytes in one Ceph pool (STR-160).
///
/// New volumes in the pool are copy-on-write clones of it, so an image is
/// written to a pool once instead of once per VM. To an agent it is a volume
/// like any other, made from an image and never attached. It has its own table
/// because users don't own it: it is in no list, quota or role binding.
///
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class CephImageBase: Model, @unchecked Sendable {
    static let schema = "ceph_image_bases"

    /// Also the id of its volume on the agent, and so of its RBD image.
    @ID(key: .id)
    var id: UUID?

    @Parent(key: "storage_pool_id")
    var pool: StoragePool

    /// Nil once the artifact is deleted or replaced, whatever deleted it. The
    /// sweep then asks for the base's removal.
    @OptionalParent(key: "image_artifact_id")
    var artifact: ImageArtifact?

    @ProtocolEnum(key: "desired_status")
    var desiredStatus: DesiredVolumeStatus

    @Field(key: "generation")
    var generation: Int64

    /// Whether the agent has reported the bytes in the pool.
    @Field(key: "ready")
    var ready: Bool

    /// Why the import or the removal failed at this generation. New volumes
    /// import the image themselves while this is set.
    @OptionalField(key: "last_error")
    var lastError: String?

    /// The agent that imports or removes it. Nil when no agent can.
    @OptionalField(key: "agent_id")
    var agentId: String?

    /// When its removal was asked for.
    @OptionalField(key: "removal_requested_at")
    var removalRequestedAt: Date?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    init() {}
}

struct CreateCephImageBases: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            CREATE TABLE ceph_image_bases (
                id uuid PRIMARY KEY,
                storage_pool_id uuid NOT NULL REFERENCES storage_pools (id),
                image_artifact_id uuid REFERENCES image_artifacts (id) ON DELETE SET NULL,
                desired_status text NOT NULL CHECK (desired_status IN ('Present', 'Absent')),
                generation bigint NOT NULL,
                ready boolean NOT NULL,
                last_error text,
                agent_id text,
                removal_requested_at timestamptz,
                created_at timestamptz NOT NULL DEFAULT now(),
                CONSTRAINT uq_ceph_image_bases_artifact UNIQUE (storage_pool_id, image_artifact_id)
            )
            """
        ).run()
        // Every report and every desired state looks up its agent's bases.
        try await sql.raw("CREATE INDEX idx_ceph_image_bases_agent ON ceph_image_bases (agent_id)").run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("DROP TABLE ceph_image_bases").run()
    }
}

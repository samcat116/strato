import Crypto
import Fluent
import Foundation
import Vapor

/// Stores application-level settings and secrets
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class AppSetting: Model, @unchecked Sendable {
    static let schema = "app_settings"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "key")
    var key: String

    @Field(key: "value")
    var value: String

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(id: UUID? = nil, key: String, value: String) {
        self.id = id
        self.key = key
        self.value = value
    }

    // MARK: - Known Keys

    /// Secret keying WebAuthn decoy credentials (see `DecoyKeyService`). The
    /// raw value predates that use: this key originally signed image-download
    /// URLs, and keeping the stored name means existing deployments keep the
    /// same secret — and therefore stable decoys — across the retirement of
    /// URL signing (issue #493).
    static let decoyCredentialKey = "image_download_signing_key"

    /// Half of the secret that signs sandbox preview passes (see
    /// `SandboxPreviews`).
    static let sandboxPreviewKey = "sandbox_preview_signing_key"
}

extension AppSetting {
    /// The deployment's secret with this name: 256 random bits in hex,
    /// generated on first use. Replicas that ask at the same time agree,
    /// because the loser of the insert reads the winner's.
    static func secret(named key: String, on db: any Database) async throws -> String {
        func stored() async throws -> String? {
            try await AppSetting.query(on: db).filter(\.$key == key).first()?.value
        }
        if let value = try await stored() { return value }
        let bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let value = bytes.map { String(format: "%02x", $0) }.joined()
        do {
            try await AppSetting(key: key, value: value).save(on: db)
            db.logger.info("Generated and stored a new deployment secret", metadata: ["setting": .string(key)])
            return value
        } catch {
            if let value = try await stored() { return value }
            throw error
        }
    }
}

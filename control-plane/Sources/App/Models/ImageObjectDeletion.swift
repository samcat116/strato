import Fluent
import Foundation
import Vapor

/// Durable intent to remove bytes from the image object store (STR-369).
///
/// Written in the same transaction that removes the database row which owned
/// the bytes, and deleted only once the store has confirmed the delete. Until
/// then `ImageObjectCleanup` retries it with backoff, across restarts and on
/// any replica, so a failed or interrupted cleanup is never forgotten.
///
/// Safety: this mutable Fluent model stays inside one logical operation.
final class ImageObjectDeletion: Model, @unchecked Sendable {
    static let schema = "image_object_deletions"

    @ID(key: .id)
    var id: UUID?

    /// One object key, or an image prefix when `isPrefix` is set.
    @Field(key: "object_key")
    var objectKey: String

    @Field(key: "is_prefix")
    var isPrefix: Bool

    /// Failed cleanup attempts so far.
    @Field(key: "attempts")
    var attempts: Int

    /// Earliest PostgreSQL time the next attempt may run. A deletion that
    /// follows a live fetch lease starts past that lease, so a worker that
    /// was still finishing its write cannot recreate bytes after the last
    /// attempt.
    @Field(key: "next_attempt_at")
    var nextAttemptAt: Date

    @OptionalField(key: "claimed_until")
    var claimedUntil: Date?

    @OptionalField(key: "last_error")
    var lastError: String?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}
}

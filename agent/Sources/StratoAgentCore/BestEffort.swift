import Foundation
import Logging

/// Runs an independent reconciliation side effect without aborting the rest
/// of the pass. The returned flag lets callers suppress dependent work while
/// the next level-triggered sync remains responsible for retrying the step.
@discardableResult
public func attempt(
    _ logger: Logger,
    _ step: String,
    _ body: () async throws -> Void
) async -> Bool {
    do {
        try await body()
        return true
    } catch {
        logger.error(
            "Network reconcile step failed",
            metadata: [
                "step": .string(step),
                "error": .string(error.localizedDescription),
            ])
        return false
    }
}

/// One failed best-effort network step retained for the observed-state report.
public struct ReconcileStepFailure: Sendable, Equatable {
    public let message: String
    public let classification: FailureClassification
    /// Nil means the failed step was global and affects every network in the
    /// pass. An empty set means the failure belonged only to retired objects.
    public let affectedNetworkIds: Set<UUID>?

    public init(
        message: String,
        classification: FailureClassification,
        affectedNetworkIds: Set<UUID>? = nil
    ) {
        self.message = message
        self.classification = classification
        self.affectedNetworkIds = affectedNetworkIds
    }
}

/// Runs a best-effort step while returning the failure instead of reducing it
/// to a log line. Used by reconcilers whose caller publishes observed state.
/// `affectedNetworkIds` is only worked out for a step that failed, because
/// finding them goes through every network of the site.
public func observeAttempt(
    _ logger: Logger,
    _ step: String,
    affectedNetworkIds: @autoclosure () -> Set<UUID>? = nil,
    _ body: () async throws -> Void
) async -> ReconcileStepFailure? {
    do {
        try await body()
        return nil
    } catch {
        logger.error(
            "Network reconcile step failed",
            metadata: [
                "step": .string(step),
                "error": .string(error.localizedDescription),
            ])
        return ReconcileStepFailure(
            message: "\(step): \(error.localizedDescription)",
            classification: (error as? any ClassifiableError)?.failureClassification ?? .transient,
            affectedNetworkIds: affectedNetworkIds())
    }
}

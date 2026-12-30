import Vapor

/// Why a VM cannot be moved to another host.
struct VMMoveRefusal: AbortError, Equatable {
    enum Cause: Sendable {
        /// Something about the VM that waiting does not change.
        case vm
        /// Something about the VM that ends by itself.
        case passing
        /// No other host can take it as things are.
        case hosts
    }

    let cause: Cause
    /// The whole answer to somebody who asked for the move.
    let reason: String
    /// The same for a list of VMs that cannot move, as a sentence of its own.
    let detail: String

    var status: HTTPResponseStatus { .conflict }

    private init(cause: Cause, reason: String, detail: String) {
        self.cause = cause
        self.reason = reason
        self.detail = detail
    }

    /// - Parameter why: worded to follow a colon.
    init(_ cause: Cause, _ why: String) {
        self.init(
            cause: cause, reason: "This VM cannot be moved: \(why)",
            detail: why.prefix(1).uppercased() + why.dropFirst())
    }

    static func stays(_ why: String) -> Self { Self(.vm, why) }

    static let notAllowed = stays("you do not have permission to move it.")

    static let alreadyMoving = Self(
        cause: .passing, reason: VMMigrationFreeze.refusal, detail: "It is already being moved.")

    static let changedMeanwhile = Self(
        cause: .passing, reason: "The VM or its target host changed in the meantime. Try again.",
        detail: "It or its target host changed while the move was starting.")

    static func noHost(because reasons: Set<String>) -> Self {
        let reason =
            reasons.isEmpty
            ? "No other host in this VM's site is online and takes new work."
            : "No other host in this VM's site can take it. Reasons found: "
                + reasons.sorted().joined(separator: "; ") + "."
        return Self(cause: .hosts, reason: reason, detail: reason)
    }

    static func noRoom(_ error: SchedulerError) -> Self {
        let reason = "No host can take this VM: \(error.description)"
        return Self(cause: .hosts, reason: reason, detail: reason)
    }
}

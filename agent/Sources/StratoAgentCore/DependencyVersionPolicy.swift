import Foundation
import StratoShared

/// A software release, compared number by number, so `26.03` equals `26.3.0`.
public struct SoftwareVersion: Sendable, Comparable, CustomStringConvertible {
    private let numbers: [Int]
    /// The numbers as the software writes them, like `26.03.0`.
    public let description: String

    /// Reads the version at the start of `text`, like `v1.16.2` or
    /// `26.03.0-21.9.0-88.0-81.10`.
    public init?(parsing text: String) {
        let digits = text.drop { $0 == "v" || $0 == "V" }.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
        let parts = digits.split(separator: ".")
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count >= 2, numbers.count == parts.count, digits.first != "." else { return nil }
        self.numbers = numbers
        description = parts.joined(separator: ".")
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { !(lhs < rhs) && !(rhs < lhs) }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        for index in 0..<max(lhs.numbers.count, rhs.numbers.count) {
            let left = index < lhs.numbers.count ? lhs.numbers[index] : 0
            let right = index < rhs.numbers.count ? rhs.numbers[index] : 0
            if left != right { return left < right }
        }
        return false
    }
}

extension SoftwareVersion: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        guard let version = Self(parsing: value) else { preconditionFailure("\(value) is not a version") }
        self = version
    }
}

/// Which versions of a host's software Strato works with.
///
/// A version below the minimum lacks something Strato needs, so the host gets no
/// new work that depends on it. A version with a known problem still works, so
/// the problem is only shown: hosts often can't get the fixed release yet.
/// A version that can't be read is not judged.
public struct DependencyVersionPolicy: Sendable {
    public struct KnownProblem: Sendable {
        /// The first release with the problem, or nil when all earlier ones have it.
        let since: SoftwareVersion?
        let fixedIn: SoftwareVersion
        let message: String
    }

    let software: String
    let minimum: SoftwareVersion?
    let knownProblems: [KnownProblem]

    init(software: String, minimum: SoftwareVersion? = nil, knownProblems: [KnownProblem] = []) {
        self.software = software
        self.minimum = minimum
        self.knownProblems = knownProblems
    }

    func incompatibility(of version: SoftwareVersion) -> NodeDependencyFailureReason? {
        guard let minimum, version < minimum else { return nil }
        return .init(
            code: .incompatibleVersion,
            message: "This host has \(software) \(version), and Strato needs \(minimum) or later")
    }

    func warning(for version: SoftwareVersion) -> NodeDependencyFailureReason? {
        let messages =
            knownProblems
            .filter { version < $0.fixedIn && $0.since.map { version >= $0 } ?? true }
            .map(\.message)
        guard !messages.isEmpty else { return nil }
        return .init(
            code: .incompatibleVersion,
            message: (["\(software) is version \(version)"] + messages).joined(separator: ". "))
    }
}

extension DependencyVersionPolicy {
    static let ovnHost = Self(software: "OVN", minimum: AdvertiserRouter.minimumOVN)

    /// The site's `ovn-northd`, which often runs on another host.
    static let ovnCentral = Self(
        software: "The site's central OVN service",
        knownProblems: [
            .init(since: nil, fixedIn: AdvertiserRouter.minimumOVN, message: "Strato needs 26.03 or later"),
            // STR-411
            .init(
                since: "26.03", fixedIn: "26.03.3",
                message: "After a security group rule is removed, connections that are already open keep half working. "
                    + "26.03.3 fixes this"),
        ])

    /// 10.0 is the first with `redistribute table-direct`.
    static let frr = Self(software: "FRR", minimum: "10.0")

    static let firecracker = Self(
        software: "Firecracker",
        // The first with `network_overrides`, which restoring a sandbox needs.
        minimum: "1.12",
        knownProblems: [
            .init(
                since: "1.16", fixedIn: "1.16.2",
                message: "The host can't reach a sandbox again after it was stopped and started. 1.16.2 fixes this")
        ])

    /// SPIRE supports agents up to one minor release behind the server, and
    /// Strato's server is 1.16.1.
    static let spireAgent = Self(
        software: "The SPIRE agent",
        knownProblems: [
            .init(
                since: nil, fixedIn: "1.15",
                message: "Strato's SPIRE server supports 1.15 and later. "
                    + "Run the agent's installer with --upgrade-spire-agent")
        ])
}

extension NodeDependencyInspection {
    /// This inspection with what the policy says about the version added.
    ///
    /// - Parameter isRequired: Whether this host needs the software. If not, a
    ///   version that is too old is only mentioned.
    func judged(
        by policy: DependencyVersionPolicy, version text: String?, isRequired: Bool = true
    ) -> NodeDependencyInspection {
        guard let version = text.flatMap(SoftwareVersion.init(parsing:)) else { return self }
        let incompatibility = policy.incompatibility(of: version)
        guard let verdict = incompatibility ?? policy.warning(for: version) else { return self }
        let isIncompatible = incompatibility != nil && isRequired
        return NodeDependencyInspection(
            supervisorState: supervisorState, installedVersion: installedVersion, daemonVersion: daemonVersion,
            compatibility: isIncompatible ? .incompatible : compatibility,
            functionalState: functionalState,
            reason: isIncompatible
                ? verdict
                : .init(
                    code: reason?.code ?? verdict.code,
                    message: [reason?.message, verdict.message].compactMap { $0 }.joined(separator: ". ")),
            isNeeded: isNeeded)
    }
}

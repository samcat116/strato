import Foundation
import StratoShared

/// A software release, compared number by number, so `26.03` equals `26.3.0`.
public struct SoftwareVersion: Sendable, Comparable, CustomStringConvertible, Encodable {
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

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    var major: Int { numbers[0] }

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
public struct DependencyVersionPolicy: Sendable, Encodable {
    public struct KnownProblem: Sendable, Encodable {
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
    static let ovnHost = HostSoftwareCatalog.ovnHost.versionPolicy
    static let ovs = HostSoftwareCatalog.ovs.versionPolicy
    static let ovnCentral = HostSoftwareCatalog.ovnCentral.versionPolicy
    static let frr = HostSoftwareCatalog.frr.versionPolicy
    static let firecracker = HostSoftwareCatalog.firecracker.versionPolicy
    static let spireAgent = HostSoftwareCatalog.spireAgent.versionPolicy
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

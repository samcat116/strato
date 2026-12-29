import Crypto
import Foundation
import Vapor

// Policies that match on labels (#2010).
//
// - `who` and `except` can name everyone who carries a label. People and
//   machines carry the labels of their groups, and nothing else gives them one
//   (`GroupMembers`).
// - `where` can narrow each place to what has certain labels of its own, or the
//   same label as the caller.
//
// Such a policy is data like any other. No label makes it Cedar text, so one
// more policy costs the compiled set nothing.

/// A label key, with the value it must have or with any.
struct LabelTerm: Codable, Hashable, Sendable, Comparable {
    let key: String
    /// Nil for any value.
    var value: String?

    static func < (a: LabelTerm, b: LabelTerm) -> Bool { (a.key, a.value ?? "") < (b.key, b.value ?? "") }

    /// Whether these labels fulfil it, or nil when they don't have the key.
    func holds(in labels: [String: String]) -> Bool? {
        labels[key].map { value == nil || value == $0 }
    }

    /// `team=payments`, or `team` for any value. A `=` or `\` in the key is
    /// escaped with `\`, as in the label filter of a list.
    var text: String {
        let name = key.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "=", with: "\\=")
        return value.map { "\(name)=\($0)" } ?? name
    }

    init(key: String, value: String? = nil) {
        self.key = key
        self.value = value
    }

    init(text: String) throws {
        let (key, value) = MetadataFilter.split(text[...])
        self.init(key: key, value: value)
        try validate()
    }

    func validate() throws { try Validate.labels([key: value ?? ""], "label") }

    /// Everyone who carries this label in the organization, as a policy's rows name
    /// them. Made from the text, so that the labels a caller carries say which rows
    /// to look for, by the same index as its own ID and its groups'.
    func principal(in organizationID: UUID) -> IAMPrincipal {
        var hash = SHA256()
        // The length keeps `a` with the value `b=c` apart from `a=b` with `c`.
        hash.update(
            data: Data("\(organizationID.uuidString)|\(key.utf8.count)|\(key)|\(value.map { "=\($0)" } ?? "")".utf8))
        var bytes = Array(hash.finalize().prefix(16))
        // Marks it as made up (version 8), so that it is no row's ID.
        bytes[6] = bytes[6] & 0x0f | 0x80
        bytes[8] = bytes[8] & 0x3f | 0x80
        return IAMPrincipal(type: .label, id: bytes.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) })
    }
}

/// The labels that somebody carries in one organization. Several groups can give
/// different values of one key.
typealias CarriedLabels = [String: Set<String>]

extension CarriedLabels {
    /// Every way a policy of the organization can name who carries these.
    func principals(in organizationID: UUID) -> [IAMPrincipal] {
        flatMap { key, values in
            [LabelTerm(key: key).principal(in: organizationID)]
                + values.map { LabelTerm(key: key, value: $0).principal(in: organizationID) }
        }
    }
}

/// What a resource at a place must have for a policy to apply to it. Everything
/// in it must hold.
struct PlaceLabels: Codable, Hashable, Sendable {
    /// Labels of the resource's own.
    var labels: [LabelTerm] = []
    /// Keys of which the resource has one of the caller's values.
    var same: [String] = []

    var isEmpty: Bool { labels.isEmpty && same.isEmpty }
    var keys: Set<String> { Set(labels.map(\.key) + same) }

    /// Sorted and without duplicates, so that two that say the same are equal.
    var normalized: PlaceLabels {
        PlaceLabels(labels: Set(labels).sorted(), same: Set(same).sorted())
    }

    /// Whether these labels fulfil it. Nil when nothing speaks against it, but a
    /// label is missing on the resource or, for the same one, on the caller.
    func holds(for resource: [String: String], carried: CarriedLabels) -> Bool? {
        let answers =
            labels.map { $0.holds(in: resource) }
            + same.map { key in
                guard let own = resource[key], let theirs = carried[key] else { return nil }
                return theirs.contains(own)
            }
        if answers.contains(false) { return false }
        return answers.contains(nil) ? nil : true
    }

    func validate() throws {
        for label in labels { try label.validate() }
        for key in same { try LabelTerm(key: key).validate() }
        guard labels.count + same.count <= Validate.maxLabels else {
            throw Abort(.badRequest, reason: "A place can be narrowed by at most \(Validate.maxLabels) labels")
        }
        if let twice = Dictionary(grouping: labels, by: \.key).filter({ Set($0.value).count > 1 }).keys.min() {
            throw Abort(
                .badRequest,
                reason: "Nothing can have two values of '\(twice)'. List the place once for each value instead")
        }
    }
}

extension PlaceLabels {
    /// For people: `class=restricted, same team`. A label with spaces or commas gets
    /// quotes, so that the label `same team` doesn't read like the same `team`.
    var text: String {
        func quoted(_ label: LabelTerm) -> String {
            let text = label.text
            return text.contains(where: { $0.isWhitespace || ",\"[]".contains($0) }) ? text.debugDescription : text
        }
        return (labels.map(quoted) + same.map { "same \(quoted(LabelTerm(key: $0)))" }).joined(separator: ", ")
    }
}

/// How a policy's labels narrow its places.
struct PolicyNarrowing: Equatable, Sendable {
    /// For each narrowed place, the ways to match. One is enough. A place that
    /// isn't here is meant as a whole.
    var places: [IAMNode: Set<PlaceLabels>] = [:]
    /// Whether a block also counts where a label is missing. Nil for an allow, which
    /// never does.
    var unlabeled: AccessPolicyEffect?

    /// Whether the policy applies to what is being asked about.
    ///
    /// - Parameters:
    ///   - labels: of the resource, or of what is about to be created.
    ///   - carried: by the caller, in the policy's organization.
    func applies(at place: IAMNode, to labels: [String: String], carried: CarriedLabels) -> Bool {
        guard let ways = places[place] else { return true }
        return ways.contains { $0.holds(for: labels, carried: carried) ?? (unlabeled == .block) }
    }
}

extension PolicyNarrowing {
    /// Whether the policy can apply to a resource with these labels for some caller.
    /// Somebody may carry any value, so of a key that must be the same only its
    /// absence matters.
    func canApply(at place: IAMNode, to labels: [String: String]) -> Bool {
        applies(at: place, to: labels, carried: labels.mapValues { [$0] })
    }
}

/// The part of a policy that its rows can't hold, as `policies.labels` stores it.
///
/// An object rather than a list: a list would become an array of JSON values in
/// PostgreSQL.
struct StoredPolicyLabels: Codable, Equatable, Sendable {
    /// The labels in who and except. The rows hold only what `principal(in:)`
    /// makes of them.
    var named: [LabelTerm]
    var places: [Place]
    var unlabeled: AccessPolicyEffect?

    struct Place: Codable, Equatable, Sendable {
        let type: IAMNodeType
        let id: UUID
        let labels: [LabelTerm]
        let same: [String]
    }

    /// Nil for a policy without any label.
    init?(_ names: AccessPolicyStore.Names) {
        named = names.labels.values.sorted()
        places = names.narrowing.places.flatMap { place, ways in
            ways.map { Place(type: place.type, id: place.id, labels: $0.labels, same: $0.same) }
        }.sorted { ($0.id.uuidString, "\($0.labels)\($0.same)") < ($1.id.uuidString, "\($1.labels)\($1.same)") }
        unlabeled = names.narrowing.unlabeled
        if named.isEmpty, places.isEmpty { return nil }
    }

    /// The keys it matches on, on either side.
    var keys: Set<String> {
        places.reduce(into: Set(named.map(\.key))) { $0.formUnion($1.labels.map(\.key) + $1.same) }
    }

    var narrowing: PolicyNarrowing {
        places.reduce(into: PolicyNarrowing(unlabeled: unlabeled)) { narrowing, place in
            narrowing.places[IAMNode(type: place.type, id: place.id), default: []].insert(
                PlaceLabels(labels: place.labels, same: place.same))
        }
    }
}

extension IAMRoleRegistry {
    /// Whether this asks a container about what is in it, or about something new
    /// there, and not about the container itself. The container's labels then say
    /// nothing about the answer.
    static func asksAboutContents(_ action: String, of node: IAMNodeType) -> Bool {
        // A record is created in its zone, which is asked about as a resource otherwise.
        if node == .dnsZone { return action == "dns:create" }
        let containers: Set<CedarEntityType> = [.project, .folder, .organization, .platform]
        guard containers.contains(node.cedarEntityType) else { return false }
        if action.hasSuffix(":create") { return true }
        switch action.prefix(while: { $0 != ":" }) {
        case "iam", "label": return false
        case "project": return node != .project
        case "folder": return node != .organizationalUnit
        default:
            // Something like `quota:read` is only ever asked of a container.
            return !containers.isSuperset(of: CedarSchemaBuilder.resourceTypes(for: action))
        }
    }
}

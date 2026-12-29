import Foundation

/// One entry of a policy's `permissions` (#2002): an action, one of Strato's
/// own sets, or, for a block, a wildcard.
///
/// Sets and wildcards are kept as written and read when a request is decided,
/// so both cover the actions a later version of Strato adds.
enum PolicyPermission: Hashable, Sendable {
    /// `vm:restart`
    case action(String)
    /// `editor`, or `vm:editor` for the part of it that is about VMs.
    case set(IAMRole, service: String?)
    /// `vm:*`, only in a block.
    case service(String)
    /// `*`, only in a block.
    case everything

    /// Reads an entry without judging it: an action that no longer exists is
    /// still an entry, one that covers nothing.
    init(_ text: String) {
        if text == "*" {
            self = .everything
            return
        }
        if let role = IAMRole(rawValue: text) {
            self = .set(role, service: nil)
            return
        }
        let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
        if parts.count == 2 {
            if parts[1] == "*" {
                self = .service(parts[0])
                return
            }
            if let role = IAMRole(rawValue: parts[1]) {
                self = .set(role, service: parts[0])
                return
            }
        }
        self = .action(text)
    }

    var text: String {
        switch self {
        case .action(let action): action
        case .set(let role, nil): role.rawValue
        case .set(let role, let service?): "\(service):\(role.rawValue)"
        case .service(let service): "\(service):*"
        case .everything: "*"
        }
    }

    func covers(_ action: String) -> Bool {
        switch self {
        case .action(let own): IAMRoleRegistry.covers([own], action)
        case .set(let role, let service):
            Self.actionsByRole[role]?.contains(action) == true
                && (service.map { action.hasPrefix("\($0):") } ?? true)
        case .service(let service): action.hasPrefix("\(service):")
        case .everything: true
        }
    }

    /// The actions this covers today.
    var actions: Set<String> { IAMRoleRegistry.allActions.filter(covers) }

    /// The seeded role this is the whole of, if any. Only such an entry means
    /// something to a server from before policies.
    var wholeRole: IAMRole? {
        if case .set(let role, nil) = self { return role }
        return nil
    }

    private static let actionsByRole = Dictionary(
        uniqueKeysWithValues: IAMRole.allCases.map { ($0, IAMRoleRegistry.actions(for: $0)) })
}

extension Collection<PolicyPermission> {
    func covers(_ action: String) -> Bool { contains { $0.covers(action) } }
}

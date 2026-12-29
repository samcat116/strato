import Fluent
import Vapor

/// What fills a group from outside Strato (#2003): SCIM, or sign-in with a
/// provider that maps a claim to the group.
struct GroupManager: Content, Equatable {
    enum Kind: String, Codable, Sendable {
        case scim
        case signIn = "sign_in"
    }

    let type: Kind
    /// The sign-in provider. SCIM has no name of its own.
    let provider: String?
    /// Whether it still can. Without a SCIM token that works, or with the provider
    /// turned off, nothing keeps the members up to date but the people here.
    let active: Bool
    /// The names of the providers that map a claim to the group and are on. Also set
    /// when the group is synced over SCIM, because both can fill one.
    private(set) var signInProviders: [UUID: String] = [:]

    private enum CodingKeys: String, CodingKey { case type, provider, active }

    var sentence: String {
        switch type {
        case .scim: "This group is synced over SCIM."
        case .signIn: Self.filled(by: provider)
        }
    }

    private static func filled(by provider: String?) -> String {
        "This group is filled when people sign in with '\(provider ?? "a provider")'."
    }

    private var isSynced: Bool { type == .scim && active }

    /// The groups among these that have one.
    static func of(_ groupIDs: Set<UUID>, on db: any Database) async throws -> [UUID: GroupManager] {
        guard !groupIDs.isEmpty else { return [:] }
        let groups = try await Group.query(on: db).filter(\.$id ~~ groupIDs).all()
        let organizations = Set(groups.map(\.$organization.id))
        var managers: [UUID: GroupManager] = [:]
        // One that is on comes first, and gives its name.
        let providers = try await OIDCProvider.query(on: db)
            .filter(\.$organization.$id ~~ organizations).sort(\.$enabled, .descending).sort(\.$name).all()
        for provider in providers {
            for id in provider.managedGroupIDs.intersection(groupIDs) {
                var manager =
                    managers[id] ?? GroupManager(type: .signIn, provider: provider.name, active: provider.enabled)
                if provider.enabled { manager.signInProviders[try provider.requireID()] = provider.name }
                managers[id] = manager
            }
        }
        let synced = groups.filter(\.scimProvisioned)
        guard !synced.isEmpty else { return managers }
        let syncing = Set(
            try await SCIMToken.query(on: db).filter(\.$organization.$id ~~ organizations).all()
                .filter(\.isValid).map(\.$organization.id))
        for group in synced {
            let id = try group.requireID()
            let isSyncing = syncing.contains(group.$organization.id)
            // Once the sync has ended, a provider that is on is what fills it.
            if !isSyncing, managers[id]?.active == true { continue }
            managers[id] = GroupManager(
                type: .scim, provider: nil, active: isSyncing, signInProviders: managers[id]?.signInProviders ?? [:])
        }
        return managers
    }

    /// Before a provider starts to fill these groups. Their machines would be out
    /// of its sight.
    static func requirePeopleOnly(in groupIDs: Set<UUID>, on db: any Database) async throws {
        for id in groupIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard try await Group.lockRow(id, on: db) else { continue }
            guard try await !hasMachines(id, on: db) else {
                let name = try await Group.find(id, on: db)?.name ?? id.uuidString
                throw Abort(
                    .conflict,
                    reason:
                        "The group '\(name)' has machines in it. Only people can be in a group that sign-in fills, so remove the machines first"
                )
            }
        }
    }

    static func hasMachines(_ groupID: UUID, on db: any Database) async throws -> Bool {
        try await GroupMachine.query(on: db).filter(\.$group.$id == groupID).count() > 0
    }

    // MARK: - Changes by hand

    /// Whether a provider decides about somebody in the group: a sync about whom it
    /// added, and sign-in about whom it added while they use a provider that still
    /// fills the group. Those added by hand can go, and so can those of whom Strato
    /// doesn't know who added them.
    func decides(about member: UserGroup.Source?, using provider: UUID?) -> Bool {
        let isFilled = provider.map { signInProviders[$0] != nil } ?? false
        return switch member {
        case .scim: isSynced
        case .signIn: isFilled
        case .scimAndSignIn: isSynced || isFilled
        case .manual, nil: false
        }
    }

    /// Refuses people whose membership a provider would decide: with a sync all of
    /// them, else those who sign in with one that fills the group.
    func requireAddable(_ userIDs: [UUID], on db: any Database) async throws {
        if isSynced {
            throw Abort(.conflict, reason: "\(sentence) Add people to it at your identity provider")
        }
        let decided = try await User.query(on: db)
            .filter(\.$id ~~ userIDs).filter(\.$oidcProvider.$id ~~ Array(signInProviders.keys))
            .sort(\.$username).first()
        guard let decided else { return }
        throw Abort(
            .conflict,
            reason:
                "\(Self.filled(by: decided.$oidcProvider.id.flatMap { signInProviders[$0] })) '\(decided.username)' signs in with it, so change their groups at that provider"
        )
    }

    /// Refuses people whom a provider put in and still decides about.
    func requireRemovable(_ userIDs: [UUID], from groupID: UUID, on db: any Database) async throws {
        let synced = try await UserGroup.query(on: db)
            .filter(\.$group.$id == groupID).filter(\.$user.$id ~~ userIDs)
            .filter(\.$source ~~ [.scim, .signIn, .scimAndSignIn])
            .join(parent: \.$user).sort(User.self, \.$username).with(\.$user).all()
        guard let member = synced.first(where: { decides(about: $0.source, using: $0.user.$oidcProvider.id) })
        else { return }
        let filler =
            member.source != .signIn && isSynced
            ? sentence : Self.filled(by: member.user.$oidcProvider.id.flatMap { signInProviders[$0] })
        throw Abort(
            .conflict,
            reason: "\(filler) It added '\(member.user.username)', so remove them at your identity provider")
    }
}

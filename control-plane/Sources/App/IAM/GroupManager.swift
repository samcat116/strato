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
    /// Every provider that maps a claim to the group, on or off.
    private(set) var providerIDs: Set<UUID> = []

    private enum CodingKeys: String, CodingKey { case type, provider, active }

    var sentence: String {
        switch type {
        case .scim: "This group is synced over SCIM."
        case .signIn: "This group is filled when people sign in with '\(provider ?? "a provider")'."
        }
    }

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
                manager.providerIDs.insert(try provider.requireID())
                managers[id] = manager
            }
        }
        let synced = groups.filter(\.scimProvisioned)
        guard !synced.isEmpty else { return managers }
        let syncing = Set(
            try await SCIMToken.query(on: db).filter(\.$organization.$id ~~ organizations).all()
                .filter(\.isValid).map(\.$organization.id))
        for group in synced {
            managers[try group.requireID()] = GroupManager(
                type: .scim, provider: nil, active: syncing.contains(group.$organization.id))
        }
        return managers
    }

    /// Before a provider starts to fill these groups. Their machines would be out
    /// of its sight.
    static func requirePeopleOnly(in groupIDs: Set<UUID>, on db: any Database) async throws {
        for id in groupIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard try await Group.lockRow(id, on: db) else { continue }
            guard try await GroupMachine.query(on: db).filter(\.$group.$id == id).count() == 0 else {
                let name = try await Group.find(id, on: db)?.name ?? id.uuidString
                throw Abort(
                    .conflict,
                    reason:
                        "The group '\(name)' has machines in it. Only people can be in a group that sign-in fills, so remove the machines first"
                )
            }
        }
    }

    // MARK: - Changes by hand

    /// Refuses people whose membership the provider decides: for SCIM all of them,
    /// for sign-in those who sign in with it.
    func requireAddable(_ userIDs: [UUID], on db: any Database) async throws {
        guard active else { return }
        switch type {
        case .scim:
            throw Abort(.conflict, reason: "\(sentence) Add people to it at your identity provider")
        case .signIn:
            let decided = try await User.query(on: db)
                .filter(\.$id ~~ userIDs).filter(\.$oidcProvider.$id ~~ providerIDs).sort(\.$username).first()
            guard let decided else { return }
            throw Abort(
                .conflict,
                reason:
                    "\(sentence) '\(decided.username)' signs in with it, so change their groups at that provider")
        }
    }

    /// Refuses people that the provider put in. Those added by hand can go, and so
    /// can those of whom Strato doesn't know who added them.
    func requireRemovable(_ userIDs: [UUID], from groupID: UUID, on db: any Database) async throws {
        guard active else { return }
        let synced = try await UserGroup.query(on: db)
            .filter(\.$group.$id == groupID).filter(\.$user.$id ~~ userIDs)
            .filter(\.$source ~~ [.scim, .signIn])
            .join(parent: \.$user).sort(User.self, \.$username).with(\.$user).first()
        guard let synced else { return }
        throw Abort(
            .conflict,
            reason: "\(sentence) It added '\(synced.user.username)', so remove them at your identity provider")
    }
}

import Foundation

/// The numeric identity an image's `User` stands for.
///
/// `User` may name an account, and only the image's own `/etc/passwd` and
/// `/etc/group` say which one. The agent looks it up while it has the unpacked
/// image at hand, so the guest gets plain numbers and a user that doesn't exist
/// fails the create with its name instead of a guest that never answers.
///
/// The rules are Docker's. A number is always an id, even if an account has it
/// as its name. The first matching line wins. A user without a group gets its
/// primary group (0 when `/etc/passwd` doesn't list it), and only a user without
/// an explicit group also gets the groups that list it as a member.
struct OCIImageUser: Equatable, Sendable {
    let uid: UInt32
    let gid: UInt32
    let supplementaryGroups: [UInt32]

    enum LookupError: Error, Equatable {
        case unknownUser(String)
        case unknownGroup(String)
        case tooManyGroups
    }

    /// Linux's limit for one process (`NGROUPS_MAX`). The guest sets the primary
    /// group among them.
    private static let maxGroups = 65536

    /// - Parameters:
    ///   - spec: `user`, `uid`, `user:group`, `uid:gid`, `uid:group` or
    ///     `user:gid`. Empty means root.
    ///   - passwd: The image's `/etc/passwd`, empty when it has none.
    ///   - group: The image's `/etc/group`, empty when it has none.
    init(spec: String, passwd: String, group: String) throws {
        let parts = spec.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let user = parts.first.flatMap { $0.isEmpty ? nil : $0 } ?? "0"
        let userID = Self.id(user)
        let requestedGroup = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil

        var account: (name: String, uid: UInt32, gid: UInt32)?
        for fields in Self.entries(in: passwd, minimumFields: 4) {
            guard let uid = Self.id(fields[2]), let gid = Self.id(fields[3]) else { continue }
            if userID == nil ? fields[0] == user : uid == userID {
                account = (fields[0], uid, gid)
                break
            }
        }
        guard let uid = userID ?? account?.uid else { throw LookupError.unknownUser(user) }
        self.uid = uid

        if let requestedGroup {
            let named = Self.entries(in: group, minimumFields: 3)
                .first { $0[0] == requestedGroup && Self.id($0[2]) != nil }
            guard let id = Self.id(requestedGroup) ?? named.flatMap({ Self.id($0[2]) }) else {
                throw LookupError.unknownGroup(requestedGroup)
            }
            gid = id
            supplementaryGroups = []
            return
        }

        let primary = account?.gid ?? 0
        gid = primary
        var groups: [UInt32] = []
        var seen: Set<UInt32> = [primary]
        for fields in Self.entries(in: group, minimumFields: 4) {
            guard let account, let id = Self.id(fields[2]),
                fields[3].split(separator: ",").contains(Substring(account.name)), seen.insert(id).inserted
            else { continue }
            groups.append(id)
            guard seen.count <= Self.maxGroups else { throw LookupError.tooManyGroups }
        }
        supplementaryGroups = groups
    }

    /// Linux reserves the all-ones id to mean "leave unchanged", and Docker
    /// stops at the signed maximum.
    private static func id(_ field: String) -> UInt32? {
        guard let value = UInt32(field), value <= UInt32(Int32.max) else { return nil }
        return value
    }

    private static func entries(in file: String, minimumFields: Int) -> some Sequence<[String]> {
        file.utf8.split(separator: UInt8(ascii: "\n")).lazy.compactMap { line in
            let fields = Substring(line).split(separator: ":", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            return fields.count >= minimumFields && !fields[0].isEmpty && !fields[0].hasPrefix("#") ? fields : nil
        }
    }
}

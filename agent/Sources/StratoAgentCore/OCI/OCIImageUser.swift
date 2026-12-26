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
    }

    /// - Parameters:
    ///   - spec: `user`, `uid`, `user:group`, `uid:gid`, `uid:group` or
    ///     `user:gid`. Empty means root.
    ///   - passwd: The image's `/etc/passwd`, empty when it has none.
    ///   - group: The image's `/etc/group`, empty when it has none.
    init(spec: String, passwd: String, group: String) throws {
        let parts = spec.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let user = parts.first.flatMap { $0.isEmpty ? nil : $0 } ?? "0"
        let requestedGroup = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil

        let userID = Self.id(user)
        let account = Self.entries(in: passwd, minimumFields: 4).lazy
            .compactMap { fields -> (name: String, uid: UInt32, gid: UInt32)? in
                guard let uid = Self.id(fields[2]), let gid = Self.id(fields[3]) else { return nil }
                return (fields[0], uid, gid)
            }
            .first { userID == nil ? $0.name == user : $0.uid == userID }
        guard let uid = userID ?? account?.uid else { throw LookupError.unknownUser(user) }
        self.uid = uid

        let groups = Self.entries(in: group, minimumFields: 3).compactMap {
            fields -> (name: String, gid: UInt32, members: [String])? in
            guard let gid = Self.id(fields[2]) else { return nil }
            let members = fields.count > 3 ? fields[3].split(separator: ",").map(String.init) : []
            return (fields[0], gid, members)
        }
        if let requestedGroup {
            guard let gid = Self.id(requestedGroup) ?? groups.first(where: { $0.name == requestedGroup })?.gid else {
                throw LookupError.unknownGroup(requestedGroup)
            }
            self.gid = gid
            supplementaryGroups = []
        } else {
            let primary = account?.gid ?? 0
            gid = primary
            var seen: Set<UInt32> = [primary]
            supplementaryGroups = groups.filter { entry in
                account.map { entry.members.contains($0.name) } ?? false
            }.map(\.gid).filter { seen.insert($0).inserted }
        }
    }

    /// Linux reserves the all-ones id to mean "leave unchanged", and Docker
    /// stops at the signed maximum.
    private static func id(_ field: String) -> UInt32? {
        guard let value = UInt32(field), value <= UInt32(Int32.max) else { return nil }
        return value
    }

    private static func entries(in file: String, minimumFields: Int) -> [[String]] {
        file.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: ":", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            return fields.count >= minimumFields && !fields[0].isEmpty && !fields[0].hasPrefix("#") ? fields : nil
        }
    }
}

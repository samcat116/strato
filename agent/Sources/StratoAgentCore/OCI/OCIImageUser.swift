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

    /// Returns a file's next line, nil at its end.
    typealias NextLine = () throws -> String?

    /// Linux's limit for one process (`NGROUPS_MAX`). The guest sets the primary
    /// group among them.
    private static let maxGroups = 65536

    /// - Parameters:
    ///   - spec: `user`, `uid`, `user:group`, `uid:gid`, `uid:group` or
    ///     `user:gid`. Empty means root.
    ///   - passwd: The image's `/etc/passwd`, no lines when it has none.
    ///   - group: The image's `/etc/group`, no lines when it has none.
    init(spec: String, passwd: NextLine, group: NextLine) throws {
        let parts = spec.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let user = parts.first.flatMap { $0.isEmpty ? nil : $0 } ?? "0"
        let userID = Self.id(user)
        let requestedGroup = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil

        var account: (name: String, uid: UInt32, gid: UInt32)?
        while account == nil, let fields = try Self.nextEntry(from: passwd, minimumFields: 4) {
            guard let uid = Self.id(fields[2]), let gid = Self.id(fields[3]) else { continue }
            if userID == nil ? fields[0] == user : uid == userID { account = (fields[0], uid, gid) }
        }
        guard let uid = userID ?? account?.uid else { throw LookupError.unknownUser(user) }
        self.uid = uid

        if let requestedGroup {
            var requestedID = Self.id(requestedGroup)
            while requestedID == nil, let fields = try Self.nextEntry(from: group, minimumFields: 3) {
                if fields[0] == requestedGroup { requestedID = Self.id(fields[2]) }
            }
            guard let requestedID else { throw LookupError.unknownGroup(requestedGroup) }
            gid = requestedID
            supplementaryGroups = []
            return
        }

        let primary = account?.gid ?? 0
        gid = primary
        var groups: [UInt32] = []
        var seen: Set<UInt32> = [primary]
        while let account, let fields = try Self.nextEntry(from: group, minimumFields: 4) {
            guard let id = Self.id(fields[2]), fields[3].split(separator: ",").contains(Substring(account.name)),
                seen.insert(id).inserted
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

    private static func nextEntry(from nextLine: NextLine, minimumFields: Int) throws -> [String]? {
        while let line = try nextLine() {
            let fields = line.split(separator: ":", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if fields.count >= minimumFields, !fields[0].isEmpty, !fields[0].hasPrefix("#") { return fields }
        }
        return nil
    }
}

import SwiftSCIM

/// What an identity provider says about a person and Strato has no use for itself. It is
/// kept so that the provider reads back what it wrote.
struct SCIMProfile: Codable, Equatable, Sendable {
    /// PostgreSQL can hold more, but nobody's name needs it.
    static let maximumLength = 256
    /// What a provider reads if it never sent a type.
    static let defaultEmailType = "work"

    var name: UserName?
    /// The display name that Strato made from the parts of the name or the username, if
    /// the provider sent none.
    var derivedDisplayName: String?
    var emailType: String?

    /// Compared here, because `UserName` belongs to another module.
    var isWithinLimits: Bool {
        [
            name?.formatted, name?.givenName, name?.middleName, name?.familyName, name?.honorificPrefix,
            name?.honorificSuffix, emailType,
        ].allSatisfy { Validate.length($0 ?? "") <= Self.maximumLength }
    }

    /// What to call someone whose provider sends no display name.
    static func derivedDisplayName(name: UserName?, username: String) -> String {
        let parts = [name?.givenName, name?.familyName].compactMap(\.self).filter { !$0.isEmpty }
        if let formatted = name?.formatted, !formatted.isEmpty { return formatted }
        return parts.isEmpty ? username : parts.joined(separator: " ")
    }
}

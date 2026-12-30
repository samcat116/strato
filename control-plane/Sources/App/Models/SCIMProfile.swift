import Foundation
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

    /// What to call someone whose provider sends no display name. Cut to what a display
    /// name can hold, because the parts of a name can be longer.
    static func derivedDisplayName(name: UserName?, username: String) -> String {
        func text(_ part: String?) -> String? {
            let trimmed = (part ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let parts = [text(name?.givenName), text(name?.familyName)].compactMap(\.self)
        let whole = text(name?.formatted) ?? (parts.isEmpty ? username : parts.joined(separator: " "))
        let limit = UserController.maximumDisplayNameLength
        guard Validate.length(whole) > limit else { return whole }
        return String(String.UnicodeScalarView(whole.unicodeScalars.prefix(limit)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

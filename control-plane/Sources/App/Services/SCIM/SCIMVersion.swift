import Crypto
import Foundation
import SwiftSCIM

/// The version of a SCIM resource, for `If-Match` and `If-None-Match`.
enum SCIMVersion {
    /// A digest of what the client sees. A timestamp of the row wouldn't do: the members
    /// of a group and the external ID are in rows of their own.
    /// - Parameter resource: The resource without its `meta`, in a fixed order.
    static func of(_ resource: some SCIMResource) throws -> String {
        let digest = SHA256.hash(data: try SCIMResponse.defaultEncoder.encode(resource))
        return "W/\"\(digest.map { String(format: "%02x", $0) }.joined().prefix(32))\""
    }
}

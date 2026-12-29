import Foundation
import SwiftASN1
import Vapor
import X509

extension UpsertObjectStorageGatewayRequest {
    /// Nil when `text` has nothing in it.
    static func caCertificates(_ text: String?) throws -> String? {
        guard let pem = text?.trimmingCharacters(in: .whitespacesAndNewlines), !pem.isEmpty else { return nil }
        guard pem.utf8.count <= 64 << 10, let documents = try? PEMDocument.parseMultiple(pemString: pem),
            !documents.isEmpty, documents.allSatisfy({ (try? Certificate(pemDocument: $0)) != nil })
        else {
            throw Abort(
                .badRequest, reason: "'caCertificates' must be PEM certificates, of at most 64 KiB altogether")
        }
        return pem
    }
}

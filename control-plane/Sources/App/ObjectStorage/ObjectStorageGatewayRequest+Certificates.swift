import SwiftASN1
import Vapor
import X509

extension UpsertObjectStorageGatewayRequest {
    static func certificates(_ pem: String) throws {
        guard pem.utf8.count <= 64 << 10, let documents = try? PEMDocument.parseMultiple(pemString: pem),
            !documents.isEmpty, documents.allSatisfy({ (try? Certificate(pemDocument: $0)) != nil })
        else {
            throw Abort(
                .badRequest, reason: "'caCertificates' must be PEM certificates, of at most 64 KiB altogether")
        }
    }
}

import Foundation

@testable import App

/// Keys that nothing was signed with, for tests that only need an issuer.
package struct StaticJWTAuthoritySource: JWTAuthoritySource {
    package let trustDomain = "strato.local"

    package init() {}

    package func fetchJWKS() async throws -> Data { Data(#"{"keys":[]}"#.utf8) }
}

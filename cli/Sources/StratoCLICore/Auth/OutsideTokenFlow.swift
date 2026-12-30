import Foundation
import StratoAPIClient

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Stores only how to obtain another outside token, never the token itself.
public enum OutsideTokenSource: Codable, Sendable, Equatable {
    case githubActions(audience: String)
    case file(path: String)
    case environment(name: String)

    public static func defaultAudience(for serverURL: URL) throws -> String {
        guard var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false),
            let scheme = components.scheme?.lowercased(), components.host != nil
        else { throw CLIError.config("The server URL has no origin for the OIDC audience.") }
        components.path = ""
        components.query = nil
        components.fragment = nil
        if (scheme == "https" && components.port == 443) || (scheme == "http" && components.port == 80) {
            components.port = nil
        }
        guard let origin = components.url?.absoluteString else {
            throw CLIError.config("The server URL has no origin for the OIDC audience.")
        }
        return origin
    }

    public func token() async throws -> String {
        try await token(environment: ProcessInfo.processInfo.environment, fetch: Self.fetch)
    }

    func token(
        environment: [String: String],
        fetch: @Sendable (URLRequest) async throws -> (Data, Int)
    ) async throws -> String {
        let value: String
        switch self {
        case .githubActions(let audience):
            let request = try Self.githubActionsRequest(audience: audience, environment: environment)
            let (data, status) = try await fetch(request)
            guard status == 200, data.count <= 64 * 1024,
                let response = try? JSONDecoder().decode(GitHubTokenResponse.self, from: data)
            else {
                throw CLIError.notLoggedIn("GitHub Actions could not provide an OIDC token.")
            }
            value = response.value
        case .file(let path):
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                guard data.count <= 64 * 1024, let text = String(data: data, encoding: .utf8) else {
                    throw CLIError.config("The outside token file must contain a UTF-8 JWT under 64 KiB.")
                }
                value = text
            } catch let error as CLIError {
                throw error
            } catch {
                throw CLIError.notLoggedIn(
                    "Could not read the outside token file. Provide a new token at the configured path.")
            }
        case .environment(let name):
            guard let token = environment[name] else {
                throw CLIError.notLoggedIn("The outside token environment variable \(name) is missing.")
            }
            value = token
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 64 * 1024 else {
            throw CLIError.notLoggedIn("The outside token is empty or too large. Provide a fresh token.")
        }
        return trimmed
    }

    private struct GitHubTokenResponse: Decodable { let value: String }

    static func githubActionsRequest(audience: String, environment: [String: String]) throws -> URLRequest {
        guard let endpoint = environment["ACTIONS_ID_TOKEN_REQUEST_URL"],
            let bearer = environment["ACTIONS_ID_TOKEN_REQUEST_TOKEN"], !bearer.isEmpty
        else {
            throw CLIError.notLoggedIn("GitHub Actions needs permissions: id-token: write to provide an OIDC token.")
        }
        guard var components = URLComponents(string: endpoint), components.scheme?.lowercased() == "https",
            components.host != nil, components.user == nil, components.password == nil,
            !audience.isEmpty
        else { throw CLIError.config("GitHub Actions supplied an invalid OIDC request URL or audience.") }
        components.queryItems =
            (components.queryItems ?? []).filter { $0.name != "audience" }
            + [URLQueryItem(name: "audience", value: audience)]
        guard let url = components.url else { throw CLIError.config("Invalid GitHub Actions OIDC request URL.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        return request
    }

    private static func fetch(_ request: URLRequest) async throws -> (Data, Int) {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CLIError.network("GitHub Actions returned a non-HTTP OIDC response.")
        }
        return (data, http.statusCode)
    }
}

public struct ServiceAccountLogin: Codable, Sendable, Equatable {
    public let accountID: UUID
    public let source: OutsideTokenSource

    public init(accountID: UUID, source: OutsideTokenSource) {
        self.accountID = accountID
        self.source = source
    }
}

/// Exchanges a freshly obtained outside token using the key of this login.
public struct OutsideTokenFlow: Sendable {
    private let client: any APIProtocol

    public init(client: any APIProtocol) { self.client = client }

    public init(serverURL: URL, signer: ProofSigner) {
        client = StratoClient.publicEndpoints(serverURL: serverURL, signer: signer)
    }

    public func exchange(_ login: ServiceAccountLogin) async throws -> Components.Schemas.OAuthTokenExchangeResponse {
        let outsideToken = try await login.source.token()
        let output = try await client.oauthToken(
            body: .urlEncodedForm(
                .init(
                    grantType: .urn_colon_ietf_colon_params_colon_oauth_colon_grantType_colon_tokenExchange,
                    serviceAccountId: login.accountID.uuidString,
                    subjectToken: outsideToken,
                    subjectTokenType: .urn_colon_ietf_colon_params_colon_oauth_colon_tokenType_colon_jwt,
                    requestedTokenType: .urn_colon_ietf_colon_params_colon_oauth_colon_tokenType_colon_accessToken)))
        switch output {
        case .ok(let response):
            guard case .OAuthTokenExchangeResponse(let token) = try response.body.json,
                token.tokenType == .dPoP
            else { throw CLIError.unexpectedResponse("The server did not bind the service account token to this key.") }
            return token
        case .badRequest:
            throw CLIError.notLoggedIn(
                "The outside token was refused. Provide a fresh token that matches this service account's trust.")
        case .tooManyRequests:
            throw CLIError.api(status: 429, message: "Too many outside token exchange attempts. Try again later.")
        case .unsupportedMediaType:
            throw CLIError.api(status: 415, message: "Could not exchange the outside token.")
        case .undocumented(let status, _):
            throw CLIError.api(status: status, message: "Could not exchange the outside token.")
        }
    }
}

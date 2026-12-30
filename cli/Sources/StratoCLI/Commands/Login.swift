import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension Components.Schemas.IAMRole: @retroactive ExpressibleByArgument {}

struct Login: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Sign in through a browser or as a service account in CI."
    )

    @Option(name: .long, help: "Control plane URL (required the first time).")
    var server: String?

    @Option(name: .long, help: "Context name to store the login under.")
    var context: String?

    @Option(
        name: .long,
        help: "Limit this session to these actions, comma-separated (e.g. 'vm:*,volume:read'). Default: no limit.")
    var actions: String?

    @Option(name: .long, help: "Limit this session to one role's actions: viewer, operator, editor or admin.")
    var role: Components.Schemas.IAMRole?

    @Option(name: .long, help: "Limit this session to one node, e.g. 'project'. Requires --node-id.")
    var nodeType: String?

    @Option(name: .long, help: "The id of the node named by --node-type.")
    var nodeId: String?

    @Option(name: .long, help: "Service account UUID for browserless OIDC sign-in.")
    var serviceAccount: String?

    @Option(name: .long, help: "Read the outside OIDC token from this file, including on renewal.")
    var oidcTokenFile: String?

    @Option(name: .long, help: "Read the outside OIDC token from this environment variable.")
    var oidcTokenEnv: String?

    @Option(name: .long, help: "Audience requested from GitHub Actions (defaults to the server origin).")
    var oidcAudience: String?

    func run() async throws {
        try await runHandlingCLIErrors {
            let directory = ConfigStore.defaultDirectory()
            let configStore = ConfigStore(directory: directory)
            let credentialStore = CredentialStore(directory: directory)
            var config = try configStore.load()

            // Resolve which context this login belongs to: an explicit
            // --context, else the current one, else "default".
            let contextName = context ?? config.currentContext ?? "default"
            var contextConfig =
                config.contexts[contextName]
                ?? ContextConfig(server: server ?? "")
            if let server {
                contextConfig.server = server
            }
            guard !contextConfig.server.isEmpty else {
                throw CLIError.config("No server known for context '\(contextName)'. Pass --server <url>.")
            }
            guard let serverURL = URL(string: contextConfig.server), serverURL.scheme != nil else {
                throw CLIError.config("Invalid server URL '\(contextConfig.server)'.")
            }

            if let serviceAccount {
                guard let accountID = UUID(uuidString: serviceAccount) else {
                    throw CLIError.config("--service-account must be a UUID.")
                }
                guard actions == nil, role == nil, nodeType == nil, nodeId == nil else {
                    throw CLIError.config("Service account sign-in does not accept user session restrictions.")
                }
                let login = ServiceAccountLogin(
                    accountID: accountID, source: try outsideTokenSource(serverURL: serverURL))
                let key = DeviceKey.create()
                let token = try await OutsideTokenFlow(serverURL: serverURL, signer: ProofSigner(key)).exchange(login)
                try credentialStore.store(
                    StoredCredentials(
                        accessToken: token.accessToken,
                        expiresAt: Date().addingTimeInterval(TimeInterval(token.expiresIn)),
                        deviceKey: key, serviceAccount: login),
                    for: contextName)
                config.contexts[contextName] = contextConfig
                if config.currentContext == nil { config.currentContext = contextName }
                try configStore.save(config)
                print("Signed in as a service account. Context '\(contextName)' -> \(contextConfig.server)")
                return
            }
            guard oidcTokenFile == nil, oidcTokenEnv == nil, oidcAudience == nil else {
                throw CLIError.config("Outside token options require --service-account.")
            }

            let clientName = "strato CLI on \(hostname())"
            let key = DeviceKey.create()
            let flow = DeviceFlow(serverURL: serverURL, signer: try ProofSigner(key))
            let authorization = try await flow.start(
                clientName: clientName, restriction: try requestedRestriction())

            print("To sign in, visit:\n")
            print("    \(authorization.verificationUriComplete)\n")
            print("and enter the code: \(authorization.userCode)\n")
            Browser.open(authorization.verificationUriComplete)
            print("Waiting for approval in the browser...")
            // Into a pipe or a file, the link would otherwise appear only at the end.
            fflush(nil)

            let token = try await flow.pollForToken(authorization)

            try credentialStore.store(
                StoredCredentials(
                    accessToken: token.accessToken,
                    refreshToken: token.refreshToken,
                    expiresAt: Date().addingTimeInterval(TimeInterval(token.expiresIn)),
                    // Older control planes ignore the key.
                    deviceKey: token.tokenType.lowercased() == "dpop" ? key : nil
                ),
                for: contextName
            )

            config.contexts[contextName] = contextConfig
            if config.currentContext == nil {
                config.currentContext = contextName
            }
            try configStore.save(config)

            print("Signed in. Context '\(contextName)' -> \(contextConfig.server)")
        }
    }

    private func outsideTokenSource(serverURL: URL) throws -> OutsideTokenSource {
        guard oidcTokenFile == nil || oidcTokenEnv == nil else {
            throw CLIError.config("Pass either --oidc-token-file or --oidc-token-env, not both.")
        }
        if let oidcTokenFile {
            guard oidcAudience == nil else { throw CLIError.config("--oidc-audience is only for GitHub Actions.") }
            let path = URL(fileURLWithPath: (oidcTokenFile as NSString).expandingTildeInPath).standardizedFileURL.path
            return .file(path: path)
        }
        if let oidcTokenEnv {
            guard oidcAudience == nil else { throw CLIError.config("--oidc-audience is only for GitHub Actions.") }
            return .environment(name: oidcTokenEnv)
        }
        return .githubActions(audience: try oidcAudience ?? OutsideTokenSource.defaultAudience(for: serverURL))
    }

    /// The restriction to ask for, or nil when none of the narrowing flags were
    /// given. The server validates the contents; this only checks the shape, so
    /// a typo costs a message rather than a round trip.
    private func requestedRestriction() throws -> Components.Schemas.CredentialRestriction? {
        let actionList = actions?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        if actionList != nil && role != nil {
            throw CLIError.config("Pass either --actions or --role, not both.")
        }
        if (nodeType == nil) != (nodeId == nil) {
            throw CLIError.config("--node-type and --node-id must be given together.")
        }
        guard actionList != nil || role != nil || nodeType != nil else { return nil }

        if let nodeId, Foundation.UUID(uuidString: nodeId) == nil {
            throw CLIError.config("--node-id must be a UUID.")
        }
        // A node scope with no action list is still a narrowing: everything the
        // owner can do, but only inside that subtree.
        return .init(
            role: role.map { .init(value1: $0) },
            actions: actionList ?? (role == nil ? ["*"] : nil),
            nodeType: nodeType,
            nodeId: nodeId)
    }

    private func hostname() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        gethostname(&buffer, buffer.count)
        return String(cString: buffer, encoding: .utf8) ?? "unknown host"
    }
}

struct Logout: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Sign out and revoke this device's tokens."
    )

    @Option(name: .long, help: "Context to sign out of (defaults to current-context).")
    var context: String?

    func run() async throws {
        try await runHandlingCLIErrors {
            let directory = ConfigStore.defaultDirectory()
            let configStore = ConfigStore(directory: directory)
            let credentialStore = CredentialStore(directory: directory)
            let config = try configStore.load()

            guard let contextName = context ?? config.currentContext else {
                throw CLIError.config("No context to sign out of.")
            }

            try await credentialStore.withRefreshLock {
                guard let credentials = try credentialStore.credentials(for: contextName) else {
                    print("Not signed in for context '\(contextName)'.")
                    return
                }

                var revocationError: (any Error)?
                if let contextConfig = config.contexts[contextName],
                    let serverURL = URL(string: contextConfig.server)
                {
                    do {
                        let flow = DeviceFlow(
                            serverURL: serverURL, signer: try credentials.deviceKey.map { try ProofSigner($0) })
                        try await flow.revoke(
                            token: credentials.serviceAccount == nil
                                ? credentials.refreshToken ?? credentials.accessToken : credentials.accessToken,
                            requireServiceAccountSupport: credentials.serviceAccount != nil)
                    } catch { revocationError = error }
                } else if credentials.serviceAccount != nil {
                    revocationError = CLIError.config("The service account context has no server for token revocation.")
                }
                try credentialStore.delete(for: contextName)
                if credentials.serviceAccount != nil, let revocationError {
                    throw CLIError.network(
                        "Local credentials were removed, but remote token revocation could not be confirmed: \(revocationError)"
                    )
                }
                print("Signed out of context '\(contextName)'.")
            }
        }
    }
}

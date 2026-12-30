import Fluent
import Vapor

/// `App bootstrap` — seed the first administrator, organization, and project of
/// a fresh deployment, and print the claim link where that person registers a
/// passkey.
///
/// Guard: refuses outright when any user already exists. This is the same
/// trust-on-first-use model as the web flow (the first registrant becomes
/// system admin), so the command needs no extra "I really mean it" flag — on a
/// deployment that has any user at all it does nothing.
///
/// The administrator is always a person (STR-178), and the command creates no
/// other credential: an API key printed here would be a permanent one with full
/// access. Scripts sign in with `strato login` and use `strato api`. Runs after
/// `configure`, so migrations and the IAM role registry are already in place.
struct BootstrapCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(
            name: "admin-email",
            help: """
                Email of the person who will administer this deployment. Required. Seeds them as \
                the first admin and prints a one-time claim link for registering a passkey.
                """)
        var adminEmail: String?

        @Option(
            name: "username",
            help: "Username for the seeded admin user (default: the local part of --admin-email)")
        var username: String?

        @Option(name: "org-name", help: "Organization name (default: Default Organization)")
        var orgName: String?

        @Option(name: "project-name", help: "Project name (default: Default Project)")
        var projectName: String?

        @Flag(name: "quiet", short: "q", help: "Print only the claim link on stdout")
        var quiet: Bool
    }

    var help: String {
        "Seed the first admin + organization + project and print the admin's claim link. Refuses if any user exists."
    }

    struct RefusedError: Error, CustomStringConvertible {
        var description: String {
            "bootstrap refused: users already exist. This command only seeds an empty deployment."
        }
    }

    struct MissingAdminEmailError: Error, CustomStringConvertible {
        var description: String {
            """
            bootstrap refused: pass --admin-email with the address of the person who will \
            administer this deployment. They register a passkey in a browser.
            """
        }
    }

    struct UnusableDerivedUsernameError: Error, CustomStringConvertible {
        let localPart: String
        let reason: String
        var description: String {
            """
            bootstrap refused: cannot derive a username from --admin-email — \(reason) \
            (local part '\(localPart)'). Pass --username explicitly.
            """
        }
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let app = context.application
        let console = context.console

        guard try await User.isFirstUser(on: app.db) else {
            console.error("Refusing to bootstrap: one or more users already exist.")
            console.error("This command only seeds a brand-new deployment; manage access through the UI/API instead.")
            throw RefusedError()
        }

        guard let adminEmail = signature.adminEmail else { throw MissingAdminEmailError() }
        let email = try UserController.validateEmail(adminEmail)
        let username = try Self.resolveUsername(signature.username, adminEmail: email)
        let orgName = signature.orgName ?? "Default Organization"
        // A label, not a role: nothing resolves a project by name (issue #1059),
        // so `--project-name` is free to be anything. It did matter once — VM
        // and sandbox creates with no `projectId` looked for a project named
        // exactly "Default Project", so bootstrapping with any other name left
        // an installation where those two endpoints refused and the other five
        // quietly worked.
        let projectName = signature.projectName ?? "Default Project"

        // Mirrors UserController.finishRegistration (first user ⇒ system admin)
        // followed by OrganizationController.create — but as ONE transaction
        // covering every relational row. A failure at any point rolls everything
        // back, keeping `isFirstUser` true so the command can simply be re-run.
        let user = User(username: username, email: email, displayName: username)
        let organization = Organization(name: orgName, description: "Created by `App bootstrap`")
        // Minted outside the transaction, so the raw value survives for
        // printing; only its hash is ever stored.
        let claimToken = AccountClaimToken.generateToken()
        let claimExpiresAt = Date().addingTimeInterval(UserController.claimTokenTTL)

        let project = try await app.db.transaction { db -> Project in
            // Re-ask under the registration lock. The check above is a
            // courtesy that fails the command with a readable message; this is
            // the one that holds, because a concurrent self-registration could
            // have created the first user in between.
            try await UserController.lockRegistration(on: db)
            guard try await User.isFirstUser(on: db) else { throw RefusedError() }

            try await user.save(on: db)
            let userID = try user.requireID()
            try await SystemAdmins.add(user, createdBy: userID, on: db)

            // The invite rides the same transaction as the user row, so the
            // token is visible the instant the account is — the same ordering
            // `UserController.create` relies on to keep a racing
            // /auth/register/begin from attaching a passkey to an unclaimed
            // account.
            let claim = AccountClaimToken(
                userID: userID,
                tokenHash: AccountClaimToken.hashToken(claimToken),
                tokenPrefix: AccountClaimToken.extractPrefix(claimToken),
                expiresAt: claimExpiresAt,
                createdByID: userID
            )
            try await claim.save(on: db)

            try await organization.save(on: db)
            let orgID = try organization.requireID()

            let membership = UserOrganization(userID: userID, organizationID: orgID)
            try await membership.save(on: db)
            try await RoleBindingService.grant(
                principalType: .user,
                principalID: userID,
                role: .admin,
                nodeType: .organization,
                nodeID: orgID,
                createdBy: userID,
                on: db
            )

            user.currentOrganizationId = orgID
            try await user.save(on: db)

            let project = Project(
                name: projectName,
                description: "Created by `App bootstrap`",
                organizationID: orgID,
                path: "/\(orgID.uuidString)"
            )
            try await project.save(on: db)
            let projectID = try project.requireID()
            project.path = "/\(orgID.uuidString)/\(projectID.uuidString)"
            try await project.save(on: db)

            try await RoleBindingService.grant(
                principalType: .user,
                principalID: userID,
                role: .admin,
                nodeType: .project,
                nodeID: projectID,
                createdBy: userID,
                on: db
            )

            // A default site (availability zone) so the seeded org can enroll
            // agents immediately — enrollment requires a site.
            try await Site.createDefault(forOrganization: orgID, named: orgName, on: db)
            return project
        }

        let userID = try user.requireID()
        let orgID = try organization.requireID()
        let projectID = try project.requireID()

        let claimURL = UserController.claimURL(for: claimToken, configuration: app.controlPlaneConfiguration)
        if signature.quiet {
            console.print(claimURL)
            return
        }

        console.success("Bootstrap complete.")
        console.print()
        console.print("  User:         \(username) <\(email)> (system admin, id \(userID.uuidString))")
        console.print("  Organization: \(orgName) (id \(orgID.uuidString))")
        console.print("  Project:      \(projectName) (id \(projectID.uuidString))")
        console.print("  Site:         \(Site.defaultName(forOrganizationNamed: orgName))")
        console.print()
        console.success("  Next: open this link in a browser to register your passkey.")
        console.print("  Single use, valid until \(Self.expiryFormatter.string(from: claimExpiresAt)).")
        console.print()
        console.print("    \(claimURL)")
        console.print()
        console.print("  Then sign in from a terminal with: strato login --server <url>")
        console.print()
        console.warning("The link's origin comes from WEBAUTHN_RELYING_PARTY_ORIGIN and must match")
        console.warning("the URL you browse to, or the passkey ceremony will fail.")
    }

    /// The seeded account's username: the flag when given, otherwise the admin
    /// email's local part.
    ///
    /// Derived local parts and explicit flags follow the same identity grammar.
    /// Invalid local parts require an explicit conforming --username.
    private static func resolveUsername(_ explicit: String?, adminEmail: String) throws -> String {
        if let explicit { return try UserController.validateUsername(explicit) }

        let localPart = String(adminEmail.prefix { $0 != "@" })
        guard localPart.unicodeScalars.allSatisfy(UserController.usernameAllowedCharacters.contains) else {
            throw UnusableDerivedUsernameError(
                localPart: localPart,
                reason: "it contains characters a username may not")
        }
        do {
            return try UserController.validateUsername(localPart)
        } catch {
            throw UnusableDerivedUsernameError(
                localPart: localPart,
                reason: "it is not between 3 and 64 characters")
        }
    }

    private static let expiryFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm 'UTC'"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()
}

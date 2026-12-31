import Fluent
import Testing
import Vapor

import AppTestSupport
@testable import App

@Suite("Bootstrap Command Tests", .postgresFixture)
struct BootstrapCommandTests {
    @discardableResult
    private func runBootstrap(_ app: Application, arguments: [String] = []) async throws -> CaptureConsole {
        var input = CommandInput(arguments: ["bootstrap"] + arguments)
        let signature = try BootstrapCommand.Signature(from: &input)
        let console = CaptureConsole()
        var context = CommandContext(console: console, input: input)
        context.application = app
        try await BootstrapCommand().run(using: context, signature: signature)
        return console
    }

    @Test("Seeds a claimable admin, org, project and IAM bindings, and no API key")
    func seedsEverything() async throws {
        try await withTestApp { app in
            let console = try await runBootstrap(
                app,
                arguments: [
                    "--quiet", "--username", "ci-user", "--admin-email", "ci@example.com",
                    "--org-name", "CI Org", "--project-name", "E2E",
                ])

            let user = try #require(try await User.query(on: app.db).first())
            #expect(user.username == "ci-user")
            #expect(user.email == "ci@example.com")
            #expect(try await user.isSystemAdmin(on: app.db))

            let org = try #require(try await Organization.query(on: app.db).first())
            #expect(org.name == "CI Org")
            #expect(user.currentOrganizationId == org.id)

            let membership = try #require(try await UserOrganization.query(on: app.db).first())
            #expect(try await membership.shownRole(on: app.db) == IAMRole.admin.seededID)

            let project = try #require(try await Project.query(on: app.db).first())
            #expect(project.name == "E2E")
            let expectedPath = "/\(org.id!.uuidString)/\(project.id!.uuidString)"
            #expect(project.path == expectedPath)

            // Explicit authoritative admin bindings on both the org and project.
            let orgBindings = try await RoleBinding.query(on: app.db)
                .filter(\.$nodeType == IAMNodeType.organization.rawValue).filter(\.$nodeID == org.id!).active().all()
            #expect(orgBindings.map(\.roleID) == [IAMRole.admin.seededID])
            let projectBindings = try await RoleBinding.query(on: app.db)
                .filter(\.$nodeType == IAMNodeType.project.rawValue).filter(\.$nodeID == project.id!).active().all()
            #expect(projectBindings.map(\.roleID) == [IAMRole.admin.seededID])

            // --quiet prints exactly the claim link. It carries the one raw
            // token the stored hash matches, and the invite is live.
            #expect(console.lines.count == 1)
            let claimURL = try #require(console.lines.first).trimmingCharacters(in: .whitespacesAndNewlines)
            let rawToken = try #require(claimURL.split(separator: "=").last.map(String.init))
            let claim = try #require(try await AccountClaimToken.query(on: app.db).first())
            #expect(claim.tokenHash == AccountClaimToken.hashToken(rawToken))
            #expect(claim.$user.id == user.id)
            #expect(claim.isValid)

            // A permanent key with full access is not part of setting up.
            let keyCount = try await APIKey.query(on: app.db).count()
            #expect(keyCount == 0)
        }
    }

    @Test("The username comes from the admin's address")
    func derivesUsername() async throws {
        try await withTestApp { app in
            try await runBootstrap(app, arguments: ["--quiet", "--admin-email", "ada.lovelace@example.com"])
            let user = try #require(try await User.query(on: app.db).first())
            #expect(user.username == "ada.lovelace")
        }
    }

    @Test("Refuses without the address of an administrator")
    func missingAdminEmailRefuses() async throws {
        try await withTestApp { app in
            await #expect(throws: BootstrapCommand.MissingAdminEmailError.self) {
                try await runBootstrap(app, arguments: ["--quiet"])
            }
            let userCount = try await User.query(on: app.db).count()
            #expect(userCount == 0)
        }
    }

    /// Explicit names override derivation and obey the same account grammar.
    @Test("Explicit bootstrap identifiers follow the shared grammar")
    func invalidExplicitUsername() async throws {
        try await withTestApp { app in
            await #expect(throws: Abort.self) {
                try await runBootstrap(
                    app, arguments: ["--quiet", "--admin-email", "ada@example.com", "--username", "ci"])
            }
            let userCount = try await User.query(on: app.db).count()
            #expect(userCount == 0)
        }
    }

    @Test("--username wins over the address-derived name")
    func explicitUsernameOverridesDerivation() async throws {
        try await withTestApp { app in
            try await runBootstrap(
                app, arguments: ["--quiet", "--admin-email", "ada@example.com", "--username", "ci-user"])
            let user = try #require(try await User.query(on: app.db).first())
            #expect(user.username == "ci-user")
        }
    }

    /// The prose path is what an interactive operator actually reads, and it is
    /// the only place the claim link appears outside `--quiet`.
    @Test("The human output carries the claim link, its expiry, and the origin warning")
    func humanOutputCarriesTheClaimLink() async throws {
        try await withTestApp { app in
            let console = try await runBootstrap(app, arguments: ["--admin-email", "ada@example.com"])
            let output = console.lines.joined(separator: "\n")

            let claim = try #require(try await AccountClaimToken.query(on: app.db).first())
            #expect(output.contains("/claim?token="))
            #expect(output.contains(Self.expiryText(claim.expiresAt)))
            #expect(output.contains("WEBAUTHN_RELYING_PARTY_ORIGIN"))
            #expect(output.contains("register your passkey"))
        }
    }

    /// Deriving `adaci` from `ada+ci@example.com` would seed an account under a
    /// name the operator never typed and, under `--quiet`, never sees.
    @Test("A local part needing sanitisation is refused rather than mangled")
    func mangledLocalPartRefuses() async throws {
        try await withTestApp { app in
            await #expect(throws: BootstrapCommand.UnusableDerivedUsernameError.self) {
                try await runBootstrap(app, arguments: ["--quiet", "--admin-email", "ada+ci@example.com"])
            }
            let userCount = try await User.query(on: app.db).count()
            #expect(userCount == 0)
        }
    }

    private static func expiryText(_ date: Date?) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm 'UTC'"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date ?? Date())
    }

    @Test("An address whose local part cannot make a username asks for --username")
    func underivableUsernameRefuses() async throws {
        try await withTestApp { app in
            await #expect(throws: BootstrapCommand.UnusableDerivedUsernameError.self) {
                try await runBootstrap(app, arguments: ["--quiet", "--admin-email", "a+b@example.com"])
            }
            let userCount = try await User.query(on: app.db).count()
            #expect(userCount == 0)
        }
    }

    @Test("Refuses when any user already exists")
    func refusesWhenUsersExist() async throws {
        try await withTestApp { app in
            let existing = User(username: "someone", email: "someone@example.com", displayName: "Someone")
            try await existing.save(on: app.db)

            await #expect(throws: BootstrapCommand.RefusedError.self) {
                try await runBootstrap(app, arguments: ["--quiet", "--admin-email", "ada@example.com"])
            }
            // Without the address too: e2e-up.sh tells the two refusals apart.
            await #expect(throws: BootstrapCommand.RefusedError.self) {
                try await runBootstrap(app, arguments: ["--quiet"])
            }
            let userCount = try await User.query(on: app.db).count()
            #expect(userCount == 1)
            let claimCount = try await AccountClaimToken.query(on: app.db).count()
            #expect(claimCount == 0)
            let orgCount = try await Organization.query(on: app.db).count()
            #expect(orgCount == 0)
        }
    }

    @Test("A second run refuses instead of duplicating seed data")
    func secondRunRefuses() async throws {
        try await withTestApp { app in
            let arguments = ["--quiet", "--admin-email", "ada@example.com"]
            try await runBootstrap(app, arguments: arguments)
            await #expect(throws: BootstrapCommand.RefusedError.self) {
                try await runBootstrap(app, arguments: arguments)
            }
            let claimCount = try await AccountClaimToken.query(on: app.db).count()
            #expect(claimCount == 1)
        }
    }
}

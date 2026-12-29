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

    @Test("Seeds admin user, org, project, IAM bindings, and a working API key")
    func seedsEverything() async throws {
        try await withTestApp { app in
            let console = try await runBootstrap(
                app,
                arguments: [
                    "--quiet", "--username", "ci-user", "--email", "ci@example.com",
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
            let orgBindings = try await RoleBindingService.activeBindings(
                nodeType: .organization, nodeID: org.id!, on: app.db)
            #expect(orgBindings.map(\.roleID) == [IAMRole.admin.seededID])
            let projectBindings = try await RoleBindingService.activeBindings(
                nodeType: .project, nodeID: project.id!, on: app.db)
            #expect(projectBindings.map(\.roleID) == [IAMRole.admin.seededID])

            // --quiet prints exactly the key, and its hash matches the stored row.
            let printedKey = try #require(console.lines.first).trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(console.lines.count == 1)
            #expect(printedKey.hasPrefix("sk_"))
            let apiKey = try #require(try await APIKey.query(on: app.db).first())
            #expect(apiKey.keyHash == APIKey.hashAPIKey(printedKey))
            #expect(apiKey.restriction.isUnrestricted)
            #expect(apiKey.isActive)
            #expect(apiKey.expiresAt == nil)
        }
    }

    @Test("The headless shape mints no claim invite")
    func headlessSeedIsNotClaimable() async throws {
        try await withTestApp { app in
            try await runBootstrap(app, arguments: ["--quiet"])
            let claimCount = try await AccountClaimToken.query(on: app.db).count()
            #expect(claimCount == 0)
        }
    }

    /// The STR-178 shape: the seeded admin is a person who can actually sign in.
    @Test("--admin-email seeds a claimable human and prints the claim link")
    func adminEmailSeedsClaimableHuman() async throws {
        try await withTestApp { app in
            let console = try await runBootstrap(
                app, arguments: ["--quiet", "--admin-email", "ada.lovelace@example.com"])

            let user = try #require(try await User.query(on: app.db).first())
            #expect(user.email == "ada.lovelace@example.com")
            // Derived from the local part rather than left as `bootstrap`.
            #expect(user.username == "ada.lovelace")
            #expect(try await user.isSystemAdmin(on: app.db))

            // --quiet stays machine-readable: key first, claim URL second.
            #expect(console.lines.count == 2)
            let printedKey = try #require(console.lines.first).trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(printedKey.hasPrefix("sk_"))
            let claimURL = try #require(console.lines.last).trimmingCharacters(in: .whitespacesAndNewlines)

            // The printed link carries the one raw token the stored hash matches,
            // and the invite is live — this is the whole fix, so pin it end to end.
            let rawToken = try #require(claimURL.split(separator: "=").last.map(String.init))
            let claim = try #require(try await AccountClaimToken.query(on: app.db).first())
            #expect(claim.tokenHash == AccountClaimToken.hashToken(rawToken))
            #expect(claim.$user.id == user.id)
            #expect(claim.isValid)
        }
    }

    /// Explicit names override derivation and obey the same account grammar.
    @Test("Explicit bootstrap identifiers follow the shared grammar")
    func invalidExplicitUsername() async throws {
        try await withTestApp { app in
            await #expect(throws: Abort.self) {
                try await runBootstrap(app, arguments: ["--quiet", "--username", "ci"])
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
            // The headless warning belongs to the other shape only.
            #expect(!output.contains("cannot log in to the UI"))
        }
    }

    @Test("The headless human output still warns that nobody can sign in")
    func headlessHumanOutputWarns() async throws {
        try await withTestApp { app in
            let console = try await runBootstrap(app)
            let output = console.lines.joined(separator: "\n")
            #expect(output.contains("cannot log in to the UI"))
            #expect(output.contains("--admin-email"))
            #expect(!output.contains("/claim?token="))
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

    @Test("--no-api-key seeds a passkey-only administrator")
    func noAPIKeySkipsTheKey() async throws {
        try await withTestApp { app in
            let console = try await runBootstrap(
                app, arguments: ["--quiet", "--no-api-key", "--admin-email", "ada@example.com"])

            let keyCount = try await APIKey.query(on: app.db).count()
            #expect(keyCount == 0)
            // Quiet output is one secret per line, so only the claim URL remains.
            #expect(console.lines.count == 1)
            #expect(try #require(console.lines.first).contains("/claim?token="))
        }
    }

    /// Neither passkey nor key would leave the seeded admin unreachable — the
    /// STR-178 failure, made worse.
    @Test("--no-api-key without --admin-email is refused")
    func noAPIKeyWithoutHumanRefuses() async throws {
        try await withTestApp { app in
            await #expect(throws: BootstrapCommand.UnreachableSeedError.self) {
                try await runBootstrap(app, arguments: ["--quiet", "--no-api-key"])
            }
            let userCount = try await User.query(on: app.db).count()
            #expect(userCount == 0)
        }
    }

    @Test("--admin-email refuses on a populated deployment too")
    func adminEmailRefusesWhenUsersExist() async throws {
        try await withTestApp { app in
            let existing = User(username: "someone", email: "someone@example.com", displayName: "Someone")
            try await existing.save(on: app.db)

            await #expect(throws: BootstrapCommand.RefusedError.self) {
                try await runBootstrap(app, arguments: ["--quiet", "--admin-email", "ada@example.com"])
            }
            let claimCount = try await AccountClaimToken.query(on: app.db).count()
            #expect(claimCount == 0)
        }
    }

    private static func expiryText(_ date: Date?) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm 'UTC'"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date ?? Date())
    }

    @Test("--admin-email and --email are mutually exclusive")
    func conflictingEmailFlagsRefuse() async throws {
        try await withTestApp { app in
            await #expect(throws: BootstrapCommand.ConflictingEmailError.self) {
                try await runBootstrap(
                    app,
                    arguments: ["--quiet", "--admin-email", "ada@example.com", "--email", "ci@example.com"])
            }
            let userCount = try await User.query(on: app.db).count()
            #expect(userCount == 0)
        }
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
                try await runBootstrap(app, arguments: ["--quiet"])
            }
            let userCount = try await User.query(on: app.db).count()
            #expect(userCount == 1)
            let orgCount = try await Organization.query(on: app.db).count()
            #expect(orgCount == 0)
        }
    }

    @Test("A second run refuses instead of duplicating seed data")
    func secondRunRefuses() async throws {
        try await withTestApp { app in
            try await runBootstrap(app, arguments: ["--quiet"])
            await #expect(throws: BootstrapCommand.RefusedError.self) {
                try await runBootstrap(app, arguments: ["--quiet"])
            }
            let keyCount = try await APIKey.query(on: app.db).count()
            #expect(keyCount == 1)
        }
    }
}

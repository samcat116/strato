import Fluent
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Free function so the concurrency test can fire requests from a task group
/// without capturing the (non-Sendable) test case.
private func registerConcurrently(_ app: Application, username: String) async throws -> HTTPStatus {
    var status = HTTPStatus.internalServerError
    try await app.test(.POST, "/api/users/register") { req in
        try req.content.encode(
            CreateUserRequest(
                username: username, email: "\(username)@example.com", displayName: username))
    } afterResponse: { res in
        status = res.status
    }
    return status
}

@Suite("Self-registration policy", .serialized, .postgresFixture)
final class RegistrationPolicyTests: BaseTestCase {

    private func register(
        _ app: Application,
        username: String,
        expect status: HTTPStatus
    ) async throws {
        try await app.test(.POST, "/api/users/register") { req in
            try req.content.encode(
                CreateUserRequest(
                    username: username, email: "\(username)@example.com", displayName: username))
        } afterResponse: { res in
            #expect(res.status == status)
        }
    }

    // MARK: - Setting parsing

    @Test("the setting opens or closes registration, is open when absent, and refuses other spellings")
    func testBooleanGrammar() async throws {
        for (raw, expected) in [("true", true), ("false", false), (nil, true)] as [(String?, Bool)] {
            let configuration = try await ControlPlaneConfiguration.load(
                environmentVariables: raw.map { [RegistrationPolicy.environmentKey: $0] } ?? [:], for: .testing)
            #expect(
                RegistrationPolicy.fromConfiguration(configuration).selfRegistrationEnabled == expected,
                "\(raw ?? "absent")")
        }
        await #expect(throws: ControlPlaneConfigurationError.self) {
            _ = try await ControlPlaneConfiguration.load(
                environmentVariables: [RegistrationPolicy.environmentKey: "banana"], for: .testing)
        }
    }

    @Test("Only an explicitly configured organization UUID can grant initial membership")
    func configuredMembership() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser()
            let named = try await builder.createOrganization(name: "Default Organization")
            let configured = try await builder.createOrganization(name: "New users")
            for settings in [[:], ["DEFAULT_ORGANIZATION_ID": UUID().uuidString]] {
                let configuration = try await ControlPlaneConfiguration.load(
                    environmentVariables: settings, for: .testing)
                try await RegistrationPolicy.fromConfiguration(configuration)
                    .joinDefaultOrganization(for: user, on: app.db)
                #expect(user.currentOrganizationId == nil)
            }
            let configuration = try await ControlPlaneConfiguration.load(
                environmentVariables: ["DEFAULT_ORGANIZATION_ID": try configured.requireID().uuidString],
                for: .testing)
            try await RegistrationPolicy.fromConfiguration(configuration)
                .joinDefaultOrganization(for: user, on: app.db)
            #expect(user.currentOrganizationId == configured.id)
            let memberships = try await UserOrganization.query(on: app.db)
                .filter(\.$user.$id == user.requireID()).all()
            #expect(memberships.count == 1)
            #expect(memberships.first?.$organization.id == configured.id)
            #expect(user.currentOrganizationId != named.id)
        }
    }

    // MARK: - The public endpoint

    @Test("an empty deployment reports bootstrap whatever the setting, which takes effect once a user exists")
    func testReportedPolicy() async throws {
        try await withTestApp { app in
            func report(enabled: Bool) async throws -> RegistrationPolicyResponse {
                app.registrationPolicy = RegistrationPolicy(selfRegistrationEnabled: enabled)
                let response = try await app.sendRequest(.GET, "/api/public/registration")
                #expect(response.status == .ok)
                return try response.content.decode(RegistrationPolicyResponse.self)
            }

            let empty = try await report(enabled: false)
            #expect(empty.bootstrapRequired)
            #expect(empty.selfRegistrationEnabled)

            try await setupCommonTestData(on: app.db)
            for enabled in [false, true] {
                let body = try await report(enabled: enabled)
                #expect(body.bootstrapRequired == false)
                #expect(body.selfRegistrationEnabled == enabled)
            }
        }
    }

    // MARK: - Enforcement

    /// A closed install still has to be installable: with no users there is no
    /// admin who could invite anyone, so the first account is always allowed.
    @Test("a disabled install allows the first account and refuses every later one, taken username or not")
    func testBootstrapAccountAllowedWhenDisabled() async throws {
        try await withTestApp { app in
            app.registrationPolicy = RegistrationPolicy(selfRegistrationEnabled: false)

            try await register(app, username: "first", expect: .ok)

            let created = try await User.query(on: app.db).filter(\.$username == "first").first()
            #expect(try await created?.isSystemAdmin(on: app.db) == true)

            // ...and the door closes again behind it. Hiding the login page's
            // link is cosmetic; the endpoint is what an attacker would call.
            try await register(app, username: "second", expect: .forbidden)
            let second = try await User.query(on: app.db).filter(\.$username == "second").first()
            #expect(second == nil)

            // It must not double as a username oracle: the refusal comes before
            // the conflict check, so taken and free names look alike.
            try await register(app, username: "first", expect: .forbidden)
        }
    }

    @Test("register still works when self-registration is enabled")
    func testRegisterAllowedWhenEnabled() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)
            app.registrationPolicy = RegistrationPolicy(selfRegistrationEnabled: true)

            try await register(app, username: "neo", expect: .ok)

            let created = try await User.query(on: app.db).filter(\.$username == "neo").first()
            #expect(created != nil)
            // Not the first account, so no free system-admin bit.
            #expect(try await created?.isSystemAdmin(on: app.db) == false)
        }
    }

    /// The bootstrap exemption is a predicate over rows that do not exist yet,
    /// so it cannot be held by a row lock: without serializing the check with
    /// the insert, concurrent requests each read an empty table, each pass a
    /// *disabled* gate, and each land as a system admin.
    @Test("concurrent bootstrap registrations produce exactly one account")
    func testConcurrentBootstrapRegistrationsSerialize() async throws {
        try await withTestApp { app in
            app.registrationPolicy = RegistrationPolicy(selfRegistrationEnabled: false)

            let attempts = 8
            let statuses = try await withThrowingTaskGroup(of: HTTPStatus.self) { group in
                for index in 0..<attempts {
                    group.addTask { try await registerConcurrently(app, username: "racer\(index)") }
                }
                var collected: [HTTPStatus] = []
                for try await status in group { collected.append(status) }
                return collected
            }

            #expect(statuses.filter { $0 == .ok }.count == 1)
            #expect(statuses.filter { $0 == .forbidden }.count == attempts - 1)

            let users = try await User.query(on: app.db).all()
            #expect(users.count == 1)
            #expect(try await users.first?.isSystemAdmin(on: app.db) == true)
        }
    }
}

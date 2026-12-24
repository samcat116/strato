import Testing
import Vapor
@testable import App

// These tests pass explicit values to `ControlPlaneConfiguration.load` rather
// than setting `DATABASE_TLS` in the process environment: setenv while
// another parallel test thread reads the environment (e.g. Vapor's
// `Environment.get` during `configure`) is undefined behavior on glibc.
@Suite("Database TLS Configuration")
struct DatabaseTLSConfigurationTests {
    private func tlsMode(_ raw: String?, for environment: Environment) async throws -> DatabaseTLSMode {
        try await ControlPlaneConfiguration.load(
            environmentVariables: raw.map { ["DATABASE_TLS": $0] } ?? [:], for: environment
        ).databaseTLSMode
    }

    @Test("Defaults to require outside development")
    func defaultsToRequireInProduction() async throws {
        let production = try await tlsMode(nil, for: .production)
        let testing = try await tlsMode(nil, for: .testing)
        #expect(production == .require)
        #expect(testing == .require)
    }

    @Test("Defaults to disable in development")
    func defaultsToDisableInDevelopment() async throws {
        let mode = try await tlsMode(nil, for: .development)
        #expect(mode == .disable)
    }

    @Test("Explicit value overrides the environment default")
    func explicitValueWins() async throws {
        let disabled = try await tlsMode("disable", for: .production)
        #expect(disabled == .disable)
        let preferred = try await tlsMode("prefer", for: .development)
        #expect(preferred == .prefer)
        let required = try await tlsMode("require", for: .development)
        #expect(required == .require)
    }

    @Test("Value parsing is case-insensitive")
    func caseInsensitive() async throws {
        let mode = try await tlsMode("REQUIRE", for: .development)
        #expect(mode == .require)
    }

    @Test("An unrecognized value throws rather than downgrading to plaintext")
    func invalidValueThrows() async throws {
        await #expect(throws: ControlPlaneConfigurationError.self) {
            try await tlsMode("verify-full", for: .production)
        }
    }
}

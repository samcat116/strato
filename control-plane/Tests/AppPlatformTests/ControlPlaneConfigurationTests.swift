import Foundation
import StratoShared
import Testing
import Vapor

@testable import App

@Suite("Control-plane configuration")
struct ControlPlaneConfigurationTests {
    @Test("Database lock and idle transaction budgets have bounded defaults and reject malformed values")
    func databaseSessionBudgets() async throws {
        let defaults = try await ControlPlaneConfiguration.load(environmentVariables: [:], for: .testing)
        #expect(defaults.int(.databaseLockTimeoutMS) == 5_000)
        #expect(defaults.int(.databaseIdleInTransactionTimeoutMS) == 60_000)
        for key in ["DATABASE_LOCK_TIMEOUT_MS", "DATABASE_IDLE_IN_TRANSACTION_TIMEOUT_MS"] {
            for value in ["0", "-1", "2147483648", "invalid"] {
                do {
                    _ = try await ControlPlaneConfiguration.load(environmentVariables: [key: value], for: .testing)
                    Issue.record("Expected invalid database timeout to stop startup")
                } catch {
                    #expect(String(describing: error).contains(key))
                }
            }
        }
    }

    @Test("The database pool budget has a default and rejects values outside its range")
    func databasePoolBudget() async throws {
        let defaults = try await ControlPlaneConfiguration.load(environmentVariables: [:], for: .testing)
        #expect(defaults.int(.databasePoolSize) == 16)
        let configured = try await ControlPlaneConfiguration.load(
            environmentVariables: ["DATABASE_POOL_SIZE": "40"], for: .testing)
        #expect(configured.int(.databasePoolSize) == 40)
        for value in ["0", "-1", "10001", "invalid"] {
            do {
                _ = try await ControlPlaneConfiguration.load(
                    environmentVariables: ["DATABASE_POOL_SIZE": value], for: .testing)
                Issue.record("Expected an invalid pool size to stop startup")
            } catch {
                #expect(String(describing: error).contains("DATABASE_POOL_SIZE"))
            }
        }
    }

    @Test(
        "The pool budget is divided across event loops and never leaves a loop with one connection",
        arguments: [
            (poolSize: 16, eventLoops: 1, perLoop: 16, maximum: 16),
            (poolSize: 16, eventLoops: 4, perLoop: 4, maximum: 16),
            (poolSize: 16, eventLoops: 6, perLoop: 3, maximum: 18),
            (poolSize: 16, eventLoops: 16, perLoop: 2, maximum: 32),
            (poolSize: 1, eventLoops: 1, perLoop: 2, maximum: 2),
            (poolSize: 40, eventLoops: 0, perLoop: 40, maximum: 40),
        ])
    func databasePoolSizing(poolSize: Int, eventLoops: Int, perLoop: Int, maximum: Int) {
        let sizing = DatabasePoolSizing(poolSize: poolSize, eventLoopCount: eventLoops)
        #expect(sizing.connectionsPerEventLoop == perLoop)
        #expect(sizing.maximumConnections == maximum)
    }

    @Test("Serving lock budget must be shorter than the statement budget")
    func lockBudgetPrecedesStatementBudget() async throws {
        for lock in ["5000", "6000"] {
            await #expect(throws: ControlPlaneConfigurationError.self) {
                _ = try await ControlPlaneConfiguration.load(
                    environmentVariables: ["DATABASE_STATEMENT_TIMEOUT_MS": "5000", "DATABASE_LOCK_TIMEOUT_MS": lock],
                    for: .testing)
            }
        }
        let configured = try await ControlPlaneConfiguration.load(
            environmentVariables: ["DATABASE_STATEMENT_TIMEOUT_MS": "5000", "DATABASE_LOCK_TIMEOUT_MS": "1000"],
            for: .testing)
        #expect(configured.int(.databaseLockTimeoutMS) == 1000)
    }

    @Test("Malformed values fail with the setting name and accepted input")
    func malformedValueIsActionable() async {
        do {
            _ = try await ControlPlaneConfiguration.load(
                environmentVariables: ["HTTP_TLS_ENABLED": "definitely"],
                for: .testing)
            Issue.record("Expected malformed HTTP_TLS_ENABLED to fail configuration")
        } catch let error as ControlPlaneConfigurationError {
            #expect(error.description.contains("HTTP_TLS_ENABLED"))
            #expect(error.description.contains("definitely"))
            #expect(error.description.contains("true, false, yes, no, 1, 0"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Malformed and out-of-range integers fail instead of defaulting")
    func invalidIntegersAreRejected() async {
        for raw in ["2x", "0", "65536"] {
            await #expect(throws: ControlPlaneConfigurationError.self) {
                _ = try await ControlPlaneConfiguration.load(
                    environmentVariables: ["DATABASE_PORT": raw],
                    for: .testing)
            }
        }
    }

    @Test("Unknown enum values fail instead of selecting a default")
    func invalidEnumIsRejected() async {
        await #expect(throws: ControlPlaneConfigurationError.self) {
            _ = try await ControlPlaneConfiguration.load(
                environmentVariables: ["SCHEDULING_STRATEGY": "bestfit"],
                for: .testing)
        }
    }

    @Test("The default CPU type is a portable level, and never one vendor's model")
    func defaultVMCPUType() async throws {
        func load(_ environment: [String: String]) async throws -> VMCPUType {
            try await ControlPlaneConfiguration.load(environmentVariables: environment, for: .testing)
                .defaultVMCPUType
        }
        #expect(try await load([:]) == .portable(.v3))
        #expect(try await load(["DEFAULT_VM_CPU_TYPE": "x86-64-v2"]) == .portable(.v2))
        #expect(try await load(["DEFAULT_VM_CPU_TYPE": "host"]) == .host)
        await #expect(throws: ControlPlaneConfigurationError.self) {
            try await load(["DEFAULT_VM_CPU_TYPE": "EPYC-Milan"])
        }
    }

    @Test("Webhook drain pass budget has a bounded default and accepts an override")
    func webhookDrainPassBudget() async throws {
        let defaulted = try await ControlPlaneConfiguration.load(
            environmentVariables: [:], for: .testing)
        #expect(defaulted.int(.webhookDeliveryPassBudgetSeconds) == 30)

        let configured = try await ControlPlaneConfiguration.load(
            environmentVariables: ["WEBHOOK_DELIVERY_PASS_BUDGET_SECONDS": "60"],
            for: .testing)
        #expect(configured.int(.webhookDeliveryPassBudgetSeconds) == 60)
    }

    @Test("Webhook drain pass budget rejects values outside its supported range")
    func invalidWebhookDrainPassBudgetIsRejected() async {
        for value in ["0", "3601"] {
            await #expect(throws: ControlPlaneConfigurationError.self) {
                _ = try await ControlPlaneConfiguration.load(
                    environmentVariables: ["WEBHOOK_DELIVERY_PASS_BUDGET_SECONDS": value],
                    for: .testing)
            }
        }
    }

    @Test("Explicit strings remain distinguishable from loader defaults")
    func explicitStringsRemainDistinguishable() async throws {
        let defaulted = try await ControlPlaneConfiguration.load(
            environmentVariables: [:], for: .testing)
        #expect(defaulted.string(.webauthnRelyingPartyOrigin) == "http://localhost:8080")
        #expect(defaulted.explicitlyConfiguredString(.webauthnRelyingPartyOrigin) == nil)

        let configured = try await ControlPlaneConfiguration.load(
            environmentVariables: [
                "WEBAUTHN_RELYING_PARTY_ORIGIN": "https://identity.example.com"
            ],
            for: .testing)
        #expect(
            configured.explicitlyConfiguredString(.webauthnRelyingPartyOrigin)
                == "https://identity.example.com")
    }

    @Test("OAuth keeps its frontend fallback until an origin is explicitly configured")
    func oauthFrontendFallbackUsesExplicitOrigins() async throws {
        let defaulted = try await ControlPlaneConfiguration.load(
            environmentVariables: [:], for: .testing)
        #expect(OAuthController.publicOrigin(configuration: defaulted) == "http://localhost:3000")

        let webauthn = try await ControlPlaneConfiguration.load(
            environmentVariables: [
                "WEBAUTHN_RELYING_PARTY_ORIGIN": "https://identity.example.com/"
            ],
            for: .testing)
        #expect(OAuthController.publicOrigin(configuration: webauthn) == "https://identity.example.com")

        let publicURL = try await ControlPlaneConfiguration.load(
            environmentVariables: [
                "STRATO_PUBLIC_URL": "https://strato.example.com/",
                "WEBAUTHN_RELYING_PARTY_ORIGIN": "https://identity.example.com",
            ],
            for: .testing)
        #expect(OAuthController.publicOrigin(configuration: publicURL) == "https://strato.example.com")
    }

    @Test("SSF push delivery requires an explicitly configured callback origin")
    func ssfPushEndpointUsesExplicitOrigins() async throws {
        let streamID = UUID(uuidString: "6AD6BE4A-599A-4FE4-B862-DB06994B7075")!
        let defaulted = try await ControlPlaneConfiguration.load(
            environmentVariables: [:], for: .testing)
        #expect(
            SSFService.pushEndpointURL(for: streamID, configuration: defaulted) == nil)

        let webauthn = try await ControlPlaneConfiguration.load(
            environmentVariables: [
                "WEBAUTHN_RELYING_PARTY_ORIGIN": "https://identity.example.com/"
            ],
            for: .testing)
        #expect(
            SSFService.pushEndpointURL(for: streamID, configuration: webauthn)
                == "https://identity.example.com/ssf/events/\(streamID.uuidString)")

        let callback = try await ControlPlaneConfiguration.load(
            environmentVariables: [
                "SSF_CALLBACK_BASE_URL": "https://signals.example.com/",
                "WEBAUTHN_RELYING_PARTY_ORIGIN": "https://identity.example.com",
            ],
            for: .testing)
        #expect(
            SSFService.pushEndpointURL(for: streamID, configuration: callback)
                == "https://signals.example.com/ssf/events/\(streamID.uuidString)")
    }
}

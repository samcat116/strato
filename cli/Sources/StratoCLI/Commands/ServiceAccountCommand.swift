import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct ServiceAccountCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "service-account", abstract: "Manage service accounts and registrations.",
        subcommands: [
            List.self, Create.self, Get.self, Update.self, Delete.self, Registrations.self,
            Register.self, Unregister.self, LabelsCommand<ServiceAccountMetadataTarget>.self,
            Buckets.self, OIDCTrusts.self, AddOIDCTrust.self, RemoveOIDCTrust.self,
        ])

    struct List: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "list", abstract: "List a project's service accounts.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @Argument(help: "Project id.") var project: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listServiceAccounts(path: .init(projectID: project), query: .init(filter: filters.query))
                .ok.body.json
        }
    }

    struct Create: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "create", abstract: "Create a service account.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Project id.") var project: String
        @Option(
            name: .long,
            help:
                "CreateServiceAccountRequest JSON file. Required fields include name. Optional fields include description, labels, annotations."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createServiceAccount(path: .init(projectID: project), body: .json(requestDocument(file)))
                .created.body.json
        }
    }

    struct Get: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Get a service account.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Service account id.") var serviceAccount: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getServiceAccount(path: .init(serviceAccountID: serviceAccount)).ok.body.json
        }
    }

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "update", abstract: "Update a service account.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Service account id.") var serviceAccount: String
        @Option(
            name: .long,
            help: "UpdateServiceAccountRequest JSON file. Optional fields include description, labels, annotations.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateServiceAccount(
                path: .init(serviceAccountID: serviceAccount), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct Delete: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a service account.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Service account id.") var serviceAccount: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteServiceAccount(path: .init(serviceAccountID: serviceAccount)).noContent
            return ["status": "completed", "serviceAccountID": serviceAccount]
        }
    }

    struct Registrations: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "registrations", abstract: "List the SPIFFE identities registered to a service account.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Service account id.") var serviceAccount: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listServiceAccountRegistrations(path: .init(serviceAccountID: serviceAccount)).ok.body.json
        }
    }

    struct Register: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "register", abstract: "Register a SPIFFE identity to a service account.",
            discussion: """
                Changing an eligible local registration rotates the account's bucket role ARNs.
                Run 'strato service-account buckets show' with the account ID and refresh AWS_ROLE_ARN
                for affected workloads once their site is ready.
                """)
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Service account id.") var serviceAccount: String
        @Option(
            name: .long, help: "CreateServiceAccountRegistrationRequest JSON file. Required fields include spiffeId.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createServiceAccountRegistration(
                path: .init(serviceAccountID: serviceAccount), body: .json(requestDocument(file))
            ).created.body.json
        }
    }

    struct Unregister: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "unregister", abstract: "Remove a SPIFFE identity registration from a service account.",
            discussion: """
                Changing an eligible local registration rotates the account's bucket role ARNs.
                Run 'strato service-account buckets show' with the account ID and refresh AWS_ROLE_ARN
                for affected workloads once their site is ready.
                """)
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Service account id.") var serviceAccount: String
        @Argument(help: "Registration id.") var registration: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteServiceAccountRegistration(
                path: .init(serviceAccountID: serviceAccount, registrationID: registration)
            ).noContent
            return ["status": "completed", "serviceAccountID": serviceAccount, "registrationID": registration]
        }
    }

    struct OIDCTrusts: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "oidc-trusts", abstract: "List an account's outside OIDC identities.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Service account id.") var serviceAccount: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listServiceAccountOIDCTrusts(path: .init(serviceAccountID: serviceAccount)).ok.body.json
        }
    }

    struct AddOIDCTrust: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "add-oidc-trust", abstract: "Trust an outside OIDC identity for a service account.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Service account id.") var serviceAccount: String
        @Option(
            name: .long,
            help: "JSON file with name, issuer, subject, optional audience, and optional claims.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createServiceAccountOIDCTrust(
                path: .init(serviceAccountID: serviceAccount), body: .json(requestDocument(file))
            ).created.body.json
        }
    }

    struct RemoveOIDCTrust: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "remove-oidc-trust", abstract: "Remove an outside OIDC identity and revoke its tokens.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Service account id.") var serviceAccount: String
        @Argument(help: "OIDC trust id.") var trust: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteServiceAccountOIDCTrust(
                path: .init(serviceAccountID: serviceAccount, trustID: trust)
            ).noContent
            return ["status": "completed", "serviceAccountID": serviceAccount, "trustID": trust]
        }
    }
}

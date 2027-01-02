import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension ServiceAccountCommand {
    struct Buckets: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "buckets", abstract: "Manage keyless service account bucket access.",
            discussion: "Use a SPIFFE token for strato-object-storage and the site role ARN.",
            subcommands: [Show.self, Grant.self, Revoke.self], defaultSubcommand: Show.self)

        struct Show: APIResultCommand {
            static let configuration = CommandConfiguration(abstract: "Show bucket grants by site.")
            @OptionGroup var global: GlobalOptions
            @Argument(help: "Service account id.") var id: String
            func request(_ client: any APIProtocol) async throws -> some Encodable {
                try await client.getServiceAccountBucketAccess(path: .init(serviceAccountID: id)).ok.body.json
            }
        }

        struct Grant: APIResultCommand {
            static let configuration = CommandConfiguration(
                abstract: "Let a service account use a bucket of its project.",
                discussion: "Registered local SPIFFE workloads can then use the bucket. "
                    + "Wait until the status is ready.")
            @OptionGroup var global: GlobalOptions
            @Argument(help: "Service account id.") var id: String
            @Argument(help: "Bucket id.") var bucket: String
            @Flag(name: .long, help: "Let the service account write and delete objects too.") var write = false
            func request(_ client: any APIProtocol) async throws -> some Encodable {
                try await client.setServiceAccountBucketAccess(
                    path: .init(serviceAccountID: id, bucketId: bucket),
                    body: .json(.init(access: write ? .readWrite : .read))
                ).ok.body.json
            }
        }

        struct Revoke: APIResultCommand {
            static let configuration = CommandConfiguration(
                abstract: "Revoke a service account bucket grant.",
                discussion: """
                    This rotates the role ARN for other grants at this site. Wait for ready, then refresh
                    AWS_ROLE_ARN in those workloads. Existing sessions may remain valid until expiry.
                    """)
            @OptionGroup var global: GlobalOptions
            @Argument(help: "Service account id.") var id: String
            @Argument(help: "Bucket id.") var bucket: String
            func request(_ client: any APIProtocol) async throws -> some Encodable {
                try await client.removeServiceAccountBucketAccess(
                    path: .init(serviceAccountID: id, bucketId: bucket)
                ).ok.body.json
            }
        }
    }
}

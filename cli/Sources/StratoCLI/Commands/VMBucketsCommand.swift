import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension VMCommand {
    struct Buckets: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "buckets", abstract: "Manage the buckets that a VM can use without an access key.",
            discussion: "AWS SDKs in the VM get temporary credentials from its instance metadata.",
            subcommands: [Show.self, Grant.self, Revoke.self], defaultSubcommand: Show.self)

        struct Show: APIResultCommand {
            static let configuration = CommandConfiguration(abstract: "Show the VM's buckets.")
            @OptionGroup var global: GlobalOptions
            @Argument(help: "VM id.") var id: String
            func request(_ client: any APIProtocol) async throws -> some Encodable {
                try await client.getVMBucketAccess(path: .init(vmID: id)).ok.body.json
            }
        }

        struct Grant: APIResultCommand {
            static let configuration = CommandConfiguration(
                abstract: "Let a VM use a bucket of its project.",
                discussion: "Everyone who can enter the VM can then use the bucket. "
                    + "It works once the status is ready and there is no issue.")
            @OptionGroup var global: GlobalOptions
            @Argument(help: "VM id.") var id: String
            @Argument(help: "Bucket id.") var bucket: String
            @Flag(name: .long, help: "Let the VM write and delete objects too.") var write = false
            func request(_ client: any APIProtocol) async throws -> some Encodable {
                try await client.setVMBucketAccess(
                    path: .init(vmID: id, bucketId: bucket), body: .json(.init(access: write ? .readWrite : .read))
                ).ok.body.json
            }
        }

        struct Revoke: APIResultCommand {
            static let configuration = CommandConfiguration(
                abstract: "Take a bucket away from a VM.",
                discussion: "This also stops the credentials that the VM already has, once the gateway knows.")
            @OptionGroup var global: GlobalOptions
            @Argument(help: "VM id.") var id: String
            @Argument(help: "Bucket id.") var bucket: String
            func request(_ client: any APIProtocol) async throws -> some Encodable {
                try await client.removeVMBucketAccess(path: .init(vmID: id, bucketId: bucket)).ok.body.json
            }
        }
    }
}

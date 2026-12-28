import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct StorageDeviceCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "storage-device", abstract: "Inspect storage devices and manage eligibility.",
        subcommands: [List.self, Update.self])

    struct List: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List storage devices.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Org UUID.", transform: listFilterID) var org: String?
        @Option(name: .long, help: "Site UUID.", transform: listFilterID) var site: String?
        @Option(name: .long, help: "Agent UUID.", transform: listFilterID) var agent: String?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await paging.collect(id: { $0.id }) { limit, offset in
                let page = try await client.listStorageDevices(
                    query: .init(organizationId: org, siteId: site, agentId: agent, limit: limit, offset: offset)
                ).ok.body.json
                return (page.items, page.total, page.offset)
            }
        }
    }

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "update", abstract: "Update OSD eligibility.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Device id.") var device: String
        @Option(name: .long, help: "UpdateStorageDeviceRequest JSON file. Required fields include osdEligible.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateStorageDeviceEligibility(
                path: .init(deviceId: device), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }
}

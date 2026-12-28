import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct WebhookCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "webhook", abstract: "Manage organization webhooks and deliveries.",
        subcommands: [
            List.self, Create.self, Get.self, Update.self, Delete.self, RotateSecret.self, Test.self, Deliveries.self,
            Redeliver.self,
        ])

    struct List: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "list", abstract: "List an organization's webhook subscriptions.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listWebhooks(path: .init(organizationID: org)).ok.body.json
        }
    }

    struct Create: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "create", abstract: "Create a webhook subscription.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Option(
            name: .long,
            help:
                "CreateWebhookRequest JSON file. Required fields include name, url. Optional fields include projectId, eventTypes."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createWebhook(path: .init(organizationID: org), body: .json(requestDocument(file))).created
                .body.json
        }
    }

    struct Get: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Get a webhook subscription.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Webhook id.") var webhook: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getWebhook(path: .init(organizationID: org, webhookID: webhook)).ok.body.json
        }
    }

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "update", abstract: "Update a webhook subscription.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Webhook id.") var webhook: String
        @Option(
            name: .long,
            help: "UpdateWebhookRequest JSON file. Optional fields include name, url, eventTypes, isActive.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateWebhook(
                path: .init(organizationID: org, webhookID: webhook), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct Delete: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "delete", abstract: "Delete a webhook subscription.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Webhook id.") var webhook: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteWebhook(path: .init(organizationID: org, webhookID: webhook)).noContent
            return ["status": "completed", "organizationID": org, "webhookID": webhook]
        }
    }

    struct RotateSecret: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "rotate-secret", abstract: "Rotate a webhook's signing secret.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Webhook id.") var webhook: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.rotateWebhookSecret(path: .init(organizationID: org, webhookID: webhook)).ok.body.json
        }
    }

    struct Test: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "test", abstract: "Enqueue a test event.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Webhook id.") var webhook: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.sendWebhookTestEvent(path: .init(organizationID: org, webhookID: webhook)).ok.body.json
        }
    }

    struct Deliveries: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "deliveries", abstract: "List a webhook's recent deliveries.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Webhook id.") var webhook: String
        @Option(name: .long, help: "Limit.") var limit: Int?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listWebhookDeliveries(
                path: .init(organizationID: org, webhookID: webhook), query: .init(limit: limit)
            ).ok.body.json
        }
    }

    struct Redeliver: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "redeliver", abstract: "Re-enqueue a delivery.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Webhook id.") var webhook: String
        @Argument(help: "Delivery id.") var delivery: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.redeliverWebhookDelivery(
                path: .init(organizationID: org, webhookID: webhook, deliveryID: delivery)
            ).ok.body.json
        }
    }
}

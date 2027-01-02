import Foundation
import StratoShared

/// Projects' accounts, through the Admin Ops API.
extension ObjectGatewayClient {
    /// Which Ceph cluster the gateway belongs to.
    func clusterID() async throws -> String {
        struct Answer: Decodable {
            struct Info: Decodable {
                struct Backend: Decodable { let cluster_id: String }
                let storage_backends: [Backend]
            }
            let info: Info
        }
        let response = try await admin("GET", "/info")
        guard response.status == 200 else { throw refusal(response, to: "name its cluster") }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: response.body),
            let id = answer.info.storage_backends.first?.cluster_id
        else { throw ObjectGatewayError.unexpectedAnswer("name its cluster") }
        return id
    }

    /// Makes the gateway have the account as it is wanted. Repeating it changes
    /// nothing.
    func realize(_ account: DesiredObjectAccount) async throws {
        if account.isDeleted { return try await delete(account) }
        let quota: Account.Quota
        if let existing = try await self.account(account.accountID) {
            // Another one's account under our number would get this project's data.
            guard existing.tenant == account.tenant, existing.name == account.name else {
                throw ObjectGatewayError.foreignAccount(account.accountID)
            }
            quota = existing.quota
        } else {
            let response = try await admin(
                "POST", "/account", ["id": account.accountID, "name": account.name, "tenant": account.tenant])
            guard response.status == 200 else { throw refusal(response, to: "create an account") }
            quota = try Self.account(from: response, "create an account").quota
        }
        guard !quota.isExactly(account.maxBytes) else { return }
        // The answer has the quota as the gateway understood it. It ignores what
        // it doesn't know, and says that all is well.
        let operation = "limit an account's size"
        let response = try await admin(
            "PUT", "/account",
            [
                "quota": "", "id": account.accountID, "quota-type": "account", "max-size": "\(account.maxBytes)",
                "max-objects": "-1", "enabled": "true",
            ])
        guard response.status == 200 else { throw refusal(response, to: operation) }
        guard try Self.account(from: response, operation).quota.isExactly(account.maxBytes) else {
            throw ObjectGatewayError.unexpectedAnswer(operation)
        }
    }

    private func delete(_ account: DesiredObjectAccount) async throws {
        guard let existing = try await self.account(account.accountID) else { return }
        guard existing.tenant == account.tenant, existing.name == account.name else {
            throw ObjectGatewayError.foreignAccount(account.accountID)
        }
        // The gateway keeps an account that has users, and forgets nothing else of
        // it.
        if let manager = try await manager(of: account, orMake: false) {
            try await deleteRoles(as: manager)
            // Ordinary RGW account deletion requires an empty provider list.
            // Keep the manager available for retries until ownership is resolved.
            guard try await providerARNs(as: manager).isEmpty else {
                throw ObjectGatewayError.providersRemain(account.accountID)
            }
        }
        try await deleteManager(of: account)
        let response = try await admin("DELETE", "/account", ["id": account.accountID])
        guard response.status == 200 || Self.errorCode(response) == "NoSuchKey" else {
            throw refusal(response, to: "delete an account")
        }
    }

    private func account(_ id: String) async throws -> Account? {
        let response = try await admin("GET", "/account", ["id": id])
        guard Self.errorCode(response) != "NoSuchKey" else { return nil }
        guard response.status == 200 else { throw refusal(response, to: "show an account") }
        return try Self.account(from: response, "show an account")
    }

    private static func account(from response: ObjectGatewayHTTPResponse, _ operation: String) throws -> Account {
        guard let account = try? JSONDecoder().decode(Account.self, from: response.body) else {
            throw ObjectGatewayError.unexpectedAnswer(operation)
        }
        return account
    }

    private struct Account: Decodable {
        struct Quota: Decodable {
            let enabled: Bool
            let max_size: Int64
            let max_objects: Int64

            func isExactly(_ bytes: Int64) -> Bool { enabled && max_size == bytes && max_objects < 0 }
        }
        let tenant: String
        let name: String
        let quota: Quota
    }
}

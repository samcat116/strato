import Foundation
import StratoShared

/// Access keys for clients outside Strato (#1680).
///
/// Each one is a user of its own in the project's account, `key-` and the key's
/// ID, with one policy. A user of an account may do nothing without a policy.
extension ObjectGatewayClient {
    private static let policyName = "strato"

    private static func userName(_ key: DesiredObjectKey) -> String { "key-\(key.keyID.lowercased())" }

    /// The gateway refuses the key from then on. Works for one that is gone.
    func revoke(_ key: DesiredObjectKey, in account: DesiredObjectAccount) async throws {
        let response = try await admin("DELETE", "/user", ["uid": "\(account.tenant)$\(Self.userName(key))"])
        guard response.status == 200 || Self.errorCode(response) == "NoSuchUser" else {
            throw refusal(response, to: "revoke a key")
        }
    }

    /// Makes the gateway have the key as it is wanted. Repeating it changes
    /// nothing.
    func realize(
        _ key: DesiredObjectKey, in account: DesiredObjectAccount, as manager: S3Credentials
    ) async throws {
        struct User: Decodable {
            struct Key: Decodable { let access_key: String }
            let account_id: String?
            let keys: [Key]
        }
        let name = Self.userName(key)
        let id = "\(account.tenant)$\(name)"
        var response = try await admin("GET", "/user", ["uid": id])
        if Self.errorCode(response) == "NoSuchUser" {
            guard let secret = key.optionalSecretKey else { throw ObjectGatewayError.lostKey }
            response = try await admin(
                "PUT", "/user",
                [
                    "uid": id, "display-name": name, "account-id": account.accountID, "key-type": "s3",
                    "access-key": key.accessKey, "secret-key": secret,
                ])
        }
        guard response.status == 200 else { throw refusal(response, to: "create a key") }
        guard let user = try? JSONDecoder().decode(User.self, from: response.body) else {
            throw ObjectGatewayError.unexpectedAnswer("create a key")
        }
        guard user.account_id == account.accountID else { throw ObjectGatewayError.foreignUser(id) }
        guard user.keys.map(\.access_key) == [key.accessKey] else { throw ObjectGatewayError.lostKey }
        try await setPolicy(Self.policy(for: key, tenant: account.tenant), of: name, as: manager)
    }

    /// What the key may do. It names the tenant, as the gateway takes a name
    /// without one for a bucket outside all tenants.
    static func policy(for key: DesiredObjectKey, tenant: String) -> String? {
        guard !key.buckets.values.isEmpty else { return nil }
        let buckets = key.buckets.values.sorted().map { "arn:aws:s3::\(tenant):\($0)" }
        // Never to create or delete a bucket, or to change what a bucket is: only
        // Strato does that. Nor to get past object lock.
        var ofBuckets = ["s3:GetBucketLocation", "s3:GetBucketVersioning", "s3:ListBucket", "s3:ListBucketVersions"]
        var ofObjects = [
            "s3:GetObject", "s3:GetObjectLegalHold", "s3:GetObjectRetention", "s3:GetObjectTagging",
            "s3:GetObjectVersion", "s3:GetObjectVersionTagging",
        ]
        if key.writes {
            ofBuckets.append("s3:ListBucketMultipartUploads")
            ofObjects += [
                "s3:AbortMultipartUpload", "s3:DeleteObject", "s3:DeleteObjectTagging", "s3:DeleteObjectVersion",
                "s3:DeleteObjectVersionTagging", "s3:ListMultipartUploadParts", "s3:PutObject",
                "s3:PutObjectLegalHold", "s3:PutObjectRetention", "s3:PutObjectTagging",
                "s3:PutObjectVersionTagging",
            ]
        }
        let condition =
            key.hasExpiresAt
            ? #","Condition":{"DateLessThan":{"aws:CurrentTime":"\#(iso(key.expiresAt.seconds))"}}"# : ""
        let list = { (texts: [String]) in "[" + texts.map { "\"\($0)\"" }.joined(separator: ",") + "]" }
        let statement = { (actions: [String], resources: [String]) in
            #"{"Effect":"Allow","Action":\#(list(actions)),"Resource":\#(list(resources))\#(condition)}"#
        }
        return #"{"Version":"2012-10-17","Statement":["# + statement(ofBuckets, buckets) + ","
            + statement(ofObjects, buckets.map { $0 + "/*" }) + "]}"
    }

    private static func iso(_ seconds: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(.iso8601)
    }

    private func setPolicy(_ policy: String?, of user: String, as manager: S3Credentials) async throws {
        let current = try await iam("GetUserPolicy", ["UserName": user, "PolicyName": Self.policyName], as: manager)
        let hasPolicy = Self.errorCode(current) != "NoSuchEntity"
        guard current.status == 200 || !hasPolicy else { throw refusal(current, to: "show a key's policy") }
        guard let policy else {
            guard hasPolicy else { return }
            let response = try await iam(
                "DeleteUserPolicy", ["UserName": user, "PolicyName": Self.policyName], as: manager)
            guard response.status == 200 else { throw refusal(response, to: "close a key's buckets") }
            return
        }
        // In XML, the policy's quotes are escaped.
        let text = String(decoding: current.body, as: UTF8.self).replacing("&quot;", with: "\"")
        if hasPolicy, text.contains("<PolicyDocument>\(policy)</PolicyDocument>") { return }
        let response = try await iam(
            "PutUserPolicy", ["UserName": user, "PolicyName": Self.policyName, "PolicyDocument": policy],
            as: manager)
        guard response.status == 200 else { throw refusal(response, to: "set a key's policy") }
    }

    private func iam(
        _ action: String, _ parameters: [String: String], as manager: S3Credentials
    ) async throws -> ObjectGatewayHTTPResponse {
        if !action.hasPrefix("Get"), await !mayChange() { throw ObjectGatewayError.superseded }
        let form = parameters.merging(["Action": action, "Version": "2010-05-08"]) { $1 }
        return try await signed(
            "POST", at: adminEndpoint, path: "/", query: [:],
            headers: ["content-type": "application/x-www-form-urlencoded"],
            body: Data(AWSRequestSignature.queryString(form).utf8), credentials: manager, service: "iam")
    }
}

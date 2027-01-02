import Foundation
import StratoShared

extension DesiredObjectRole {
    /// A role with no eligible identity must be removed even when its grants remain.
    func hasUsableIdentity(issuer: String) -> Bool {
        guard hasServiceAccountSubjects else { return hasSpiffeID }
        let subjects = serviceAccountSubjects.values
        return !hasSpiffeID && DesiredObjectRole.supportsIssuer(issuer)
            && (1...DesiredObjectRole.maxServiceSubjects).contains(subjects.count)
            && subjects.allSatisfy(DesiredObjectRole.supportsSubject)
    }
}

/// What VMs and service accounts may do without an access key.
///
/// Each VM has a role in the project's account, `vm-` and an ID of Strato's. The gateway
/// gives temporary credentials for it to whoever has an identity token of that
/// VM. It checks the token with the keys that the issuer publishes.
extension ObjectGatewayClient {
    private static let rolePrefix = "vm-"

    /// Makes the gateway have the role as it is wanted. Repeating it changes
    /// nothing. Policy convergence alone does not establish the fate of existing sessions.
    func realize(
        _ role: DesiredObjectRole, in account: DesiredObjectAccount, issuer: String?, as manager: S3Credentials
    ) async throws {
        let name = role.gatewayName
        let policy = Self.policy(
            reads: role.reads.values.sorted(), writes: role.writes.values.sorted(), tenant: account.tenant)
        guard let policy, let issuer else {
            return try await deleteRole(name, as: manager)
        }
        let trust: String
        if role.hasServiceAccountSubjects {
            let subjects = role.serviceAccountSubjects.values
            guard role.hasUsableIdentity(issuer: issuer) else {
                return try await deleteRole(name, as: manager)
            }
            trust = try Self.serviceTrust(subjects, issuer: issuer, account: account)
        } else if let spiffeID = role.optionalSpiffeID {
            trust = Self.trust(in: spiffeID, issuer: issuer, account: account)
        } else {
            return try await deleteRole(name, as: manager)
        }
        let operation = "make a bucket role"
        let current = try await iam("GetRole", ["RoleName": name], as: manager)
        if Self.errorCode(current) == "NoSuchEntity" {
            let response = try await iam(
                "CreateRole", ["RoleName": name, "AssumeRolePolicyDocument": trust], as: manager)
            guard response.status == 200 else { throw refusal(response, to: operation) }
        } else {
            guard current.status == 200 else { throw refusal(current, to: "show a bucket role") }
            if !Self.has(current, trust, in: "AssumeRolePolicyDocument") {
                let response = try await iam(
                    "UpdateAssumeRolePolicy", ["RoleName": name, "PolicyDocument": trust], as: manager)
                guard response.status == 200 else { throw refusal(response, to: operation) }
            }
        }
        let names = ["RoleName": name, "PolicyName": Self.policyName]
        let existing = try await iam("GetRolePolicy", names, as: manager)
        guard existing.status == 200 || Self.errorCode(existing) == "NoSuchEntity" else {
            throw refusal(existing, to: "show a bucket role")
        }
        if existing.status == 200, Self.has(existing, policy, in: "PolicyDocument") { return }
        let response = try await iam(
            "PutRolePolicy", names.merging(["PolicyDocument": policy]) { $1 }, as: manager)
        guard response.status == 200 else { throw refusal(response, to: "open buckets to a role") }
    }

    /// VM names are historical. Only the full reserved UUID form identifies
    /// a managed service account role.
    func deleteRoles(except names: [String] = [], as manager: S3Credentials) async throws {
        let wanted = Set(names)
        for name in try await roleNames(as: manager) where !wanted.contains(name) {
            let service =
                name.hasPrefix("strato-sa-")
                && UUID(uuidString: String(name.dropFirst("strato-sa-".count))) != nil
            guard name.hasPrefix(Self.rolePrefix) || (service && managesServiceRoles) else { continue }
            try await deleteRole(name, as: manager)
        }
    }

    /// Remove the policy and role. Treat already issued STS credentials as potentially valid until expiry.
    private func deleteRole(_ name: String, as manager: S3Credentials) async throws {
        for (action, parameters) in [
            ("DeleteRolePolicy", ["RoleName": name, "PolicyName": Self.policyName]),
            ("DeleteRole", ["RoleName": name]),
        ] {
            let response = try await iam(action, parameters, as: manager)
            guard response.status == 200 || Self.errorCode(response) == "NoSuchEntity" else {
                throw refusal(response, to: "delete a bucket role")
            }
        }
    }

    private func roleNames(as manager: S3Credentials) async throws -> [String] {
        var names: [String] = []
        var marker: String?
        repeat {
            var parameters = ["MaxItems": "1000"]
            parameters["Marker"] = marker
            let response = try await iam("ListRoles", parameters, as: manager)
            guard response.status == 200 else { throw refusal(response, to: "list roles") }
            // The gateway puts the tenant in front.
            names += Self.values(of: "RoleName", in: response).map { String($0.split(separator: "$").last ?? "") }
            let next = Self.values(of: "Marker", in: response).first
            guard next == nil || next != marker else { throw ObjectGatewayError.unexpectedAnswer("list roles") }
            marker = Self.values(of: "IsTruncated", in: response).first == "true" ? next : nil
        } while marker != nil
        return names
    }

    // MARK: Issuers

    /// A provider ARN identifies an issuer, not who registered it. Only add
    /// missing providers. Revoke access through the role, never by pruning
    /// a shared provider. Return only creations confirmed by this call.
    @discardableResult
    func ensureIssuers(
        _ issuers: Set<String>, in account: DesiredObjectAccount, as manager: S3Credentials
    ) async throws -> Set<String> {
        guard !issuers.isEmpty else { return [] }
        let known = try await providerARNs(as: manager)
        var added: Set<String> = []
        for issuer in issuers.sorted() where !known.contains(Self.providerARN(issuer, in: account)) {
            // Strato publishes bare keys. This placeholder does not authorize
            // certificate-bearing keys from an external provider.
            let created = try await iam(
                "CreateOpenIDConnectProvider",
                [
                    "Url": issuer, "ClientIDList.member.1": InstanceBucketAccess.audience,
                    "ThumbprintList.member.1": String(repeating: "0", count: 40),
                ], as: manager)
            if created.status == 200 {
                added.insert(Self.providerARN(issuer, in: account))
            } else if Self.errorCode(created) != "EntityAlreadyExists" {
                throw refusal(created, to: "trust the identity tokens' issuer")
            }
        }
        return added
    }

    func providerARNs(as manager: S3Credentials) async throws -> Set<String> {
        let response = try await iam("ListOpenIDConnectProviders", [:], as: manager)
        guard response.status == 200 else { throw refusal(response, to: "list identity providers") }
        return Set(Self.values(of: "Arn", in: response))
    }

    /// Finds out whether the gateway gives out temporary credentials, and takes
    /// them. Both have to be turned on.
    func checkTemporaryCredentials(as manager: S3Credentials) async throws {
        let form = ["Action": "GetSessionToken", "Version": "2011-06-15", "DurationSeconds": "900"]
        let response = try await signed(
            "POST", at: adminEndpoint, path: "/", query: [:],
            headers: ["content-type": "application/x-www-form-urlencoded"],
            body: Data(AWSRequestSignature.queryString(form).utf8), credentials: manager, service: "sts")
        guard response.status == 200, let session = TemporaryS3Credentials(response.body) else {
            throw ObjectGatewayError.noTemporaryCredentials
        }
        let list = try await signed(
            "GET", at: adminEndpoint, path: "/", query: [:],
            headers: ["x-amz-security-token": session.sessionToken],
            credentials: S3Credentials(accessKey: session.accessKey, secretKey: session.secretKey))
        guard list.status == 200 else { throw ObjectGatewayError.noTemporaryCredentials }
    }

    // MARK: Documents

    static func providerARN(_ issuer: String, in account: DesiredObjectAccount) -> String {
        "arn:aws:iam::\(account.accountID):oidc-provider/\(withoutScheme(issuer))"
    }

    /// Keep each principal's conditions together. RGW drops the scheme
    /// from provider ARNs, so check the signed issuer claim as well.
    static func serviceTrust(
        _ subjects: [String], issuer: String, account: DesiredObjectAccount
    ) throws -> String {
        let name = withoutScheme(issuer)
        let statements: [[String: Any]] = subjects.sorted().map { subject in
            [
                "Effect": "Allow", "Action": ["sts:AssumeRoleWithWebIdentity"],
                "Principal": ["Federated": [providerARN(issuer, in: account)]],
                "Condition": [
                    "StringEquals": [
                        "\(name):iss": issuer, "\(name):sub": subject, "\(name):aud": InstanceBucketAccess.audience,
                    ]
                ],
            ]
        }
        let body = try JSONSerialization.data(
            withJSONObject: ["Version": "2012-10-17", "Statement": statements],
            options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: body, as: UTF8.self)
    }

    /// Lets one VM alone take the role.
    private static func trust(in spiffeID: String, issuer: String, account: DesiredObjectAccount) -> String {
        let name = withoutScheme(issuer)
        return #"{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Federated":["#
            + #""\#(providerARN(issuer, in: account))"]},"Action":["sts:AssumeRoleWithWebIdentity"],"#
            + #""Condition":{"StringEquals":{"\#(name):sub":"\#(spiffeID)","#
            + #""\#(name):aud":"\#(InstanceBucketAccess.audience)"}}}]}"#
    }

    private static func withoutScheme(_ url: String) -> String {
        url.range(of: "://").map { String(url[$0.upperBound...]) } ?? url
    }

    /// Whether an answer has exactly this document.
    static func has(_ response: ObjectGatewayHTTPResponse, _ document: String, in element: String) -> Bool {
        // In XML, its quotes are escaped.
        String(decoding: response.body, as: UTF8.self).replacing("&quot;", with: "\"")
            .contains("<\(element)>\(document)</\(element)>")
    }

    /// What is in all elements of a name. For text without anything to escape.
    static func values(of element: String, in response: ObjectGatewayHTTPResponse) -> [String] {
        String(decoding: response.body, as: UTF8.self).components(separatedBy: "<\(element)>").dropFirst()
            .compactMap { rest in rest.range(of: "</\(element)>").map { String(rest[..<$0.lowerBound]) } }
    }

    /// Asks for something of the account's users and roles.
    func iam(
        _ action: String, _ parameters: [String: String], as manager: S3Credentials
    ) async throws -> ObjectGatewayHTTPResponse {
        let isLook = action.hasPrefix("Get") || action.hasPrefix("List")
        if !isLook, await !mayChange() { throw ObjectGatewayError.superseded }
        let form = parameters.merging(["Action": action, "Version": "2010-05-08"]) { $1 }
        return try await signed(
            "POST", at: adminEndpoint, path: "/", query: [:],
            headers: ["content-type": "application/x-www-form-urlencoded"],
            body: Data(AWSRequestSignature.queryString(form).utf8), credentials: manager, service: "iam")
    }
}

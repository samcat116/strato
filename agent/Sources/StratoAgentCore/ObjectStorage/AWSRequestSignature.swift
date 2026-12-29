import Crypto
import Foundation

/// An S3 key pair.
struct S3Credentials: Equatable, Sendable, CustomStringConvertible {
    let accessKey: String
    let secretKey: String

    /// Without the secret, because descriptions end up in logs.
    var description: String { "S3Credentials(\(accessKey))" }
}

/// Signs requests with AWS Signature Version 4, which the Ceph Object Gateway
/// wants on its S3, IAM and Admin Ops APIs alike.
struct AWSRequestSignature {
    let credentials: S3Credentials
    /// The gateway accepts any region, as long as the signature names the same.
    var region = "us-east-1"
    var service = "s3"

    /// The headers to send with the request, the signature among them.
    ///
    /// `path` is not percent-encoded, and neither is `query`.
    func headers(
        method: String, host: String, path: String, query: [String: String], headers extra: [String: String] = [:],
        body: Data, at date: Date
    ) -> [String: String] {
        let timestamp = Self.timestamp(date)
        let day = String(timestamp.prefix(8))
        let bodyHash = Self.hex(SHA256.hash(data: body))
        var headers = Dictionary(uniqueKeysWithValues: extra.map { ($0.key.lowercased(), $0.value) })
        headers["host"] = host
        headers["x-amz-date"] = timestamp
        headers["x-amz-content-sha256"] = bodyHash

        let names = headers.keys.sorted()
        let signedNames = names.joined(separator: ";")
        let request = [
            method, Self.encode(path, keepingSlashes: true), Self.queryString(query),
            names.map { "\($0):\(headers[$0]!.trimmingCharacters(in: .whitespaces))\n" }.joined(), signedNames,
            bodyHash,
        ].joined(separator: "\n")
        let scope = "\(day)/\(region)/\(service)/aws4_request"
        let text = [
            "AWS4-HMAC-SHA256", timestamp, scope, Self.hex(SHA256.hash(data: Data(request.utf8))),
        ].joined(separator: "\n")

        var key = SymmetricKey(data: Data("AWS4\(credentials.secretKey)".utf8))
        for part in [day, region, service, "aws4_request"] {
            key = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: Data(part.utf8), using: key))
        }
        let signature = Self.hex(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key))
        headers["authorization"] =
            "AWS4-HMAC-SHA256 Credential=\(credentials.accessKey)/\(scope), SignedHeaders=\(signedNames), "
            + "Signature=\(signature)"
        return headers
    }

    /// Sorted, as the signature needs it. An empty value keeps its `=`.
    static func queryString(_ query: [String: String]) -> String {
        query.map { (encode($0.key), encode($0.value)) }.sorted { $0.0 < $1.0 }.map { "\($0.0)=\($0.1)" }
            .joined(separator: "&")
    }

    /// Percent-encodes everything but RFC 3986's unreserved characters.
    static func encode(_ text: String, keepingSlashes: Bool = false) -> String {
        var allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        if keepingSlashes { allowed.insert("/") }
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    static func timestamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let part = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02dT%02d%02d%02dZ", part.year!, part.month!, part.day!, part.hour!, part.minute!,
            part.second!)
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

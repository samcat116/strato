import Foundation

/// A port of a sandbox that a preview shows.
struct SandboxPreviewTarget: Hashable, Codable, Sendable {
    let sandboxID: UUID
    let port: UInt16
}

/// Where previews are served, from `SANDBOX_PREVIEW_ORIGIN`.
///
/// `https://*.previews.example.com` gives every port of every sandbox its own
/// host name, and so its own browser origin. `https://strato.example.com:8444`
/// serves them all at one address, for deployments that have only one host
/// name: a cookie then says which preview a browser is looking at.
struct SandboxPreviewAddress: Equatable, Sendable {
    enum Invalid: Error, CustomStringConvertible {
        case notAnOrigin, sameAsStrato

        var description: String {
            switch self {
            case .notAnOrigin:
                "it must look like https://*.previews.example.com or https://strato.example.com:8444"
            case .sameAsStrato:
                "it must differ from WEBAUTHN_RELYING_PARTY_ORIGIN: what runs in a sandbox must not share Strato's origin"
            }
        }
    }

    enum Host: Equatable {
        case preview(SandboxPreviewTarget)
        /// The one address that every preview shares.
        case shared
    }

    let scheme: String
    /// Without the `*.`, in lower case.
    let hostname: String
    let port: Int?
    let isShared: Bool

    var isSecure: Bool { scheme == "https" }

    init(_ origin: String, stratoOrigin: String) throws {
        let parts = origin.split(separator: "://", maxSplits: 1).map { $0.lowercased() }
        guard parts.count == 2, ["http", "https"].contains(parts[0]) else { throw Invalid.notAnOrigin }
        let authority = parts[1].split(separator: ":", omittingEmptySubsequences: false)
        guard authority.count <= 2, let first = authority.first else { throw Invalid.notAnOrigin }
        scheme = parts[0]
        isShared = !first.hasPrefix("*.")
        hostname = String(isShared ? first : first.dropFirst(2))
        let labels = hostname.split(separator: ".", omittingEmptySubsequences: false)
        guard
            labels.allSatisfy({ label in
                !label.isEmpty && label.utf8.allSatisfy { $0 == UInt8(ascii: "-") || Self.isAlphanumeric($0) }
            })
        else { throw Invalid.notAnOrigin }
        if authority.count == 2 {
            guard let number = UInt16(authority[1]), number > 0 else { throw Invalid.notAnOrigin }
            port = Int(number) == (parts[0] == "https" ? 443 : 80) ? nil : Int(number)
        } else {
            port = nil
        }
        if isShared, Self.normalized(stratoOrigin) == self.origin(ofHost: hostname) { throw Invalid.sameAsStrato }
    }

    /// The origin a browser sees for a preview.
    func origin(of target: SandboxPreviewTarget) -> String {
        origin(
            ofHost: isShared ? hostname : "\(target.port)-\(target.sandboxID.uuidString.lowercased()).\(hostname)")
    }

    private func origin(ofHost host: String) -> String {
        "\(scheme)://\(host)" + (port.map { ":\($0)" } ?? "")
    }

    /// What a `Host` header asks for. The port in it is ignored, because it
    /// may be that of a proxy.
    func resolve(host header: String) -> Host? {
        let host = header.split(separator: ":", omittingEmptySubsequences: false)[0].lowercased()
        if isShared { return host == hostname ? .shared : nil }
        guard host.hasSuffix(".\(hostname)") else { return nil }
        let label = host.dropLast(hostname.count + 1).split(separator: "-", maxSplits: 1)
        guard label.count == 2, let port = UInt16(label[0]), port > 0, String(port) == label[0],
            let sandboxID = UUID(uuidString: String(label[1]))
        else { return nil }
        return .preview(SandboxPreviewTarget(sandboxID: sandboxID, port: port))
    }

    /// Whether a page with this `Origin` header is a preview.
    func serves(origin: String) -> Bool {
        guard let url = URLComponents(string: origin), let host = url.host, url.scheme?.lowercased() == scheme else {
            return false
        }
        let defaultPort = isSecure ? 443 : 80
        return url.port ?? defaultPort == port ?? defaultPort && resolve(host: host) != nil
    }

    private static func normalized(_ origin: String) -> String {
        guard let url = URLComponents(string: origin.lowercased()), let scheme = url.scheme, let host = url.host else {
            return origin.lowercased()
        }
        let isDefault = url.port == nil || url.port == (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host)" + (isDefault ? "" : ":\(url.port ?? 0)")
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}

import Foundation

/// A port of a sandbox that a preview shows.
struct SandboxPreviewTarget: Hashable, Codable, Sendable {
    let sandboxID: UUID
    let port: UInt16
}

/// Where previews are served, from `SANDBOX_PREVIEW_ORIGIN`.
///
/// `https://*.previews.example.com` gives every port of every sandbox its own
/// host name, and so its own browser origin. That keeps sandboxes apart from
/// each other as well as from Strato, so there is no other form.
struct SandboxPreviewAddress: Equatable, Sendable {
    struct Invalid: Error, CustomStringConvertible {
        var description: String {
            "it must look like https://*.previews.example.com, with a host name for each preview"
        }
    }

    let scheme: String
    /// Without the `*.`, in lower case.
    let hostname: String
    let port: Int?

    var isSecure: Bool { scheme == "https" }

    init(_ origin: String) throws {
        let parts = origin.split(separator: "://", maxSplits: 1).map { $0.lowercased() }
        guard parts.count == 2, ["http", "https"].contains(parts[0]) else { throw Invalid() }
        let authority = parts[1].split(separator: ":", omittingEmptySubsequences: false)
        guard authority.count <= 2, authority[0].hasPrefix("*.") else { throw Invalid() }
        scheme = parts[0]
        hostname = String(authority[0].dropFirst(2))
        let labels = hostname.split(separator: ".", omittingEmptySubsequences: false)
        guard
            labels.allSatisfy({ label in
                !label.isEmpty && label.utf8.allSatisfy { $0 == UInt8(ascii: "-") || Self.isAlphanumeric($0) }
            })
        else { throw Invalid() }
        if authority.count == 2 {
            guard let number = UInt16(authority[1]), number > 0 else { throw Invalid() }
            port = Int(number) == (parts[0] == "https" ? 443 : 80) ? nil : Int(number)
        } else {
            port = nil
        }
    }

    /// The origin a browser sees for a preview.
    func origin(of target: SandboxPreviewTarget) -> String {
        "\(scheme)://\(target.port)-\(target.sandboxID.uuidString.lowercased()).\(hostname)"
            + (port.map { ":\($0)" } ?? "")
    }

    /// What a `Host` header asks for. The port in it is ignored, because it
    /// may be that of a proxy.
    func resolve(host header: String) -> SandboxPreviewTarget? {
        let host = header.split(separator: ":", omittingEmptySubsequences: false)[0].lowercased()
        guard host.hasSuffix(".\(hostname)") else { return nil }
        let label = host.dropLast(hostname.count + 1).split(separator: "-", maxSplits: 1)
        guard label.count == 2, let port = UInt16(label[0]), port > 0, String(port) == label[0],
            let sandboxID = UUID(uuidString: String(label[1]))
        else { return nil }
        return SandboxPreviewTarget(sandboxID: sandboxID, port: port)
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}

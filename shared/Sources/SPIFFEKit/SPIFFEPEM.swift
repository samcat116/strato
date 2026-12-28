import Foundation

/// The clients translate these diagnostics into their own SPIFFE and SPIRE errors.
public struct SPIFFEDecodingError: Error, CustomStringConvertible {
    public let description: String

    package init(_ description: String) {
        self.description = description
    }
}

/// Encoding and framing for the SPIFFE Workload API and file-based identities.
public enum SPIFFEPEM {
    public static func certificate(_ der: Data) -> String {
        encode(der: der, label: "CERTIFICATE")
    }

    public static func privateKey(_ der: Data) -> String {
        encode(der: der, label: "PRIVATE KEY")
    }

    public static func certificates(concatenatedDER: Data) throws(SPIFFEDecodingError) -> [String] {
        try splitConcatenatedDER(Array(concatenatedDER)).map { certificate(Data($0)) }
    }

    /// The file-based agent accepts any PEM label. The control plane reads only certificates.
    public enum Labels: Sendable {
        case all
        case certificates
    }

    public static func blocks(in pem: String, labels: Labels) -> [String] {
        let begin = labels == .certificates ? "-----BEGIN CERTIFICATE-----" : "-----BEGIN"
        let end = labels == .certificates ? "-----END CERTIFICATE-----" : "-----END"
        var blocks: [String] = []
        var current = ""
        for line in pem.components(separatedBy: .newlines) {
            if line.contains(begin) {
                current = line + "\n"
            } else if line.contains(end) {
                current += line + "\n"
                blocks.append(current)
                current = ""
            } else if !current.isEmpty {
                current += line + "\n"
            }
        }
        return blocks
    }

    /// Split a buffer of back-to-back DER-encoded values (as the Workload API
    /// delivers certificate chains and bundles) into the individual values by
    /// walking the outer SEQUENCE headers.
    package static func splitConcatenatedDER(_ bytes: [UInt8]) throws(SPIFFEDecodingError) -> [[UInt8]] {
        var values: [[UInt8]] = []
        var index = 0

        while index < bytes.count {
            guard bytes[index] == 0x30, index + 1 < bytes.count else {
                throw SPIFFEDecodingError("Malformed DER: expected SEQUENCE at offset \(index)")
            }

            let first = Int(bytes[index + 1])
            var headerLength = 2
            var contentLength = 0

            if first < 0x80 {
                contentLength = first
            } else {
                let lengthBytes = first & 0x7F
                guard lengthBytes >= 1, lengthBytes <= 4, index + 1 + lengthBytes < bytes.count else {
                    throw SPIFFEDecodingError("Malformed DER: invalid length at offset \(index)")
                }
                for offset in 0..<lengthBytes {
                    contentLength = (contentLength << 8) | Int(bytes[index + 2 + offset])
                }
                headerLength = 2 + lengthBytes
            }

            let totalLength = headerLength + contentLength
            guard index + totalLength <= bytes.count else {
                throw SPIFFEDecodingError("Malformed DER: value at offset \(index) exceeds buffer")
            }

            values.append(Array(bytes[index..<(index + totalLength)]))
            index += totalLength
        }

        return values
    }

    /// Wrap DER bytes in a PEM envelope.
    private static func encode(der: Data, label: String) -> String {
        let base64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(base64)\n-----END \(label)-----\n"
    }
}

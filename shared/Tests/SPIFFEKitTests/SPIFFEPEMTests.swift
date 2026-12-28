import Foundation
import SPIFFEKit
import Testing

@Suite("SPIFFE certificate framing")
struct SPIFFEPEMTests {
    @Test("Concatenated short and long DER sequences keep their original order and contents")
    func splitsConcatenatedDER() throws {
        let short: [UInt8] = [0x30, 0x02, 0x05, 0x00]
        let long: [UInt8] = [0x30, 0x81, 0x80] + Array(repeating: 1, count: 128)
        #expect(try SPIFFEPEM.splitConcatenatedDER([]).isEmpty)
        #expect(try SPIFFEPEM.splitConcatenatedDER(short) == [short])
        #expect(try SPIFFEPEM.splitConcatenatedDER(short + long) == [short, long])

        let certificates = try SPIFFEPEM.certificates(concatenatedDER: Data(short + long))
        #expect(certificates == [SPIFFEPEM.certificate(Data(short)), SPIFFEPEM.certificate(Data(long))])
    }

    @Test("Malformed DER fails the whole bundle, even after a complete certificate")
    func rejectsMalformedDER() {
        let malformed: [[UInt8]] = [
            [0x02, 0x01, 0x00], [0x30], [0x30, 0x80], [0x30, 0x85], [0x30, 0x82, 0x01], [0x30, 0x10, 0x00],
        ]
        for bytes in malformed {
            #expect(throws: SPIFFEDecodingError.self) {
                _ = try SPIFFEPEM.certificates(concatenatedDER: Data([0x30, 0x00] + bytes))
            }
        }
    }

    @Test("PEM readers choose which labels to accept and skip incomplete trailing blocks")
    func matchesRequestedLabels() {
        let cert = SPIFFEPEM.certificate(Data([0x30, 0x00]))
        let key = SPIFFEPEM.privateKey(Data([1, 2, 3]))
        #expect(cert == "-----BEGIN CERTIFICATE-----\nMAA=\n-----END CERTIFICATE-----\n")
        #expect(key == "-----BEGIN PRIVATE KEY-----\nAQID\n-----END PRIVATE KEY-----\n")
        let file = "header\n" + cert + key + cert + "-----BEGIN CERTIFICATE-----\n"
        #expect(SPIFFEPEM.blocks(in: file, labels: .certificates) == [cert, cert])
        #expect(SPIFFEPEM.blocks(in: file, labels: .all) == [cert, key, cert])
    }
}

import Testing
import Foundation
import NIOCore
import Vapor
@testable import App

@Suite("ImageValidationService Tests", .serialized)
final class ImageValidationServiceTests {

    // MARK: - Test Data Helpers

    /// Creates a ByteBuffer with QCOW2 magic bytes and optional virtual size
    static func createQCOW2Buffer(virtualSize: Int64 = 10 * 1024 * 1024 * 1024) -> ByteBuffer {
        var buffer = ByteBufferAllocator().buffer(capacity: 72)

        // Magic: QFI\xFB (0x514649FB)
        buffer.writeBytes([0x51, 0x46, 0x49, 0xFB])

        // Version 3 (big-endian, 4 bytes)
        buffer.writeInteger(UInt32(3), endianness: .big)

        // Backing file offset (0 = no backing, 8 bytes)
        buffer.writeInteger(UInt64(0), endianness: .big)

        // Backing file size (4 bytes)
        buffer.writeInteger(UInt32(0), endianness: .big)

        // Cluster bits (16 = 64KB clusters, 4 bytes)
        buffer.writeInteger(UInt32(16), endianness: .big)

        // Virtual size at offset 24 (8 bytes, big-endian)
        buffer.writeInteger(UInt64(virtualSize), endianness: .big)

        // Remaining header fields (zeros)
        buffer.writeRepeatingByte(0, count: 40)

        return buffer
    }

    @Test func structuralImportGatePreservesRawAndRejectsQcowReferences() throws {
        try ImageValidationService.validateImport(headerBytes: [1, 2, 3, 4])
        var bytes = [UInt8](repeating: 0, count: 512)
        bytes.replaceSubrange(0..<4, with: ImageValidationService.qcow2Magic)
        bytes[7] = 3; bytes[23] = 9; bytes[103] = 104
        try ImageValidationService.validateImport(headerBytes: bytes)
        for offset in [15, 79] {
            var unsafe = bytes; unsafe[offset] = 4
            #expect(throws: Abort.self) { try ImageValidationService.validateImport(headerBytes: unsafe) }
        }
    }

    // MARK: - Format Detection (Header) Tests

    @Test(
        "A format is detected from its header signature, and anything else is raw",
        arguments: [
            (ImageValidationService.qcow2Magic, .qcow2),
            (Array("KDMV".utf8), .vmdk),
            (Array("vhdxfile".utf8), .vhdx),
            (Array("conectix".utf8), .vhd),
            ([], .raw),
            ([0x51, 0x46], .raw),  // only the first half of the qcow2 magic
        ] as [([UInt8], ImageFormat)])
    func detectsFormatFromHeader(signature: [UInt8], expected: ImageFormat) {
        let filler = [UInt8](repeating: 0x00, count: 32)
        #expect(ImageValidationService.detectFormat(fromHeader: signature) == expected)
        #expect(ImageValidationService.detectFormat(fromHeader: signature + filler) == expected)
    }

    @Test("Read the guest-visible size from a sparse QCOW2 header")
    func testQCOW2VirtualSize() {
        let expectedSize: Int64 = 40 * 1024 * 1024 * 1024
        var buffer = Self.createQCOW2Buffer(virtualSize: expectedSize)
        let header = buffer.readBytes(length: buffer.readableBytes) ?? []

        #expect(
            ImageValidationService.virtualSize(
                format: .qcow2, storedSize: Int64(header.count), headerBytes: header)
                == expectedSize)
    }

    @Test("Raw virtual size is its stored length")
    func testRawVirtualSize() {
        #expect(
            ImageValidationService.virtualSize(
                format: .raw, storedSize: 4096, headerBytes: []) == 4096)
    }

    @Test("A truncated QCOW2 header has no trustworthy virtual size")
    func testTruncatedQCOW2VirtualSize() {
        #expect(
            ImageValidationService.virtualSize(
                format: .qcow2, storedSize: 4, headerBytes: ImageValidationService.qcow2Magic) == nil)
    }

    /// qcow2/vhdx always carry a header signature, so its absence disproves a
    /// claim of them. A headerless file could genuinely be raw, a fixed VHD, or
    /// a flat VMDK, so those claims can't be contradicted.
    @Test(
        "Formats whose signature is mandatory are identified as such",
        arguments: [
            (ImageFormat.qcow2, true),
            (ImageFormat.vhdx, true),
            (ImageFormat.raw, false),
            (ImageFormat.vhd, false),
            (ImageFormat.vmdk, false),
        ])
    func testMustHaveHeaderSignature(format: ImageFormat, expected: Bool) {
        #expect(ImageValidationService.mustHaveHeaderSignature(format) == expected)
    }

    // MARK: - Filename Validation Tests

    @Test(
        "A filename is accepted without its directories, traversal attempts included",
        arguments: [
            ("myimage.img", "myimage.img"),
            ("myimage.iso", "myimage.iso"),
            ("myimage", "myimage"),
            ("my_image-v1.qcow2", "my_image-v1.qcow2"),
            ("path/to/myimage.qcow2", "myimage.qcow2"),
            ("../../../etc/passwd", "passwd"),
        ])
    func acceptsFilename(input: String, expected: String) throws {
        #expect(try ImageValidationService.validateFilename(input) == expected)
    }

    /// Pins the relationship rather than the contents: the two whitelists drifted
    /// once already when `ImageFormat` grew vmdk/vhd/vhdx and only the disk-image
    /// list was widened.
    @Test("Every disk-image extension is accepted on the artifact path")
    func testArtifactExtensionsSupersetOfDiskImage() throws {
        #expect(
            ImageValidationService.diskImageExtensions.isSubset(
                of: ImageValidationService.artifactExtensions))

        for ext in ImageValidationService.diskImageExtensions {
            let result = try ImageValidationService.validateArtifactFilename("disk.\(ext)")
            #expect(result == "disk.\(ext)")
        }
    }

    /// The disk whitelist is derived from `ImageFormat`, so a new case can't be
    /// added without the filename check learning about it.
    @Test("Every ImageFormat raw value is an accepted disk extension")
    func testDiskImageExtensionsCoverEveryFormat() throws {
        for format in ImageFormat.allCases {
            #expect(ImageValidationService.diskImageExtensions.contains(format.rawValue))
            let result = try ImageValidationService.validateFilename("disk.\(format.rawValue)")
            #expect(result == "disk.\(format.rawValue)")
        }
    }

    @Test(
        "Hidden, empty, unknown and unsafe filenames are refused",
        arguments: [".hidden.qcow2", "", "malware.exe", "my image.qcow2", "image@v1!.qcow2"])
    func refusesFilename(input: String) {
        #expect(throws: ImageError.self) { try ImageValidationService.validateFilename(input) }
    }
}

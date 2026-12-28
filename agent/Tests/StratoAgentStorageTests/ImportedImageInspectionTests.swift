import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

/// STR-481: what `qemu-img info` reports about a tenant's image decides
/// whether a conversion may read it.
@Suite("Imported image inspection")
struct ImportedImageInspectionTests {
    /// A sparse VMDK header (magic, version, flags, capacity) prepared the way
    /// an import is, so its path is the one `qemu-img` would report.
    private func preparedVMDK() throws -> ImportedDiskImageValidation.PreparedImage {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("inspect-\(UUID()).vmdk")
        defer { try? FileManager.default.removeItem(at: source) }
        try Data(Array("KDMV".utf8) + [1, 0, 0, 0, 0, 0, 0, 0] + [8, 0, 0, 0, 0, 0, 0, 0]).write(to: source)
        return try ImportedDiskImageValidation.prepare(filePath: source.path)
    }

    private func report(createType: String, extents: [String], backing: String? = nil) throws -> Data {
        var object: [String: Any] = [
            "format": "vmdk", "virtual-size": 4096,
            "format-specific": [
                "type": "vmdk",
                "data": ["create-type": createType, "extents": extents.map { ["filename": $0, "format": "SPARSE"] }],
            ],
        ]
        object["backing-filename"] = backing
        return try JSONSerialization.data(withJSONObject: object)
    }

    @Test("the format given to qemu-img is the signature's, never a probe")
    func argumentsNameTheFormat() throws {
        let image = try preparedVMDK()
        defer { image.remove() }
        #expect(ImportedImageInspection.arguments(for: image) == ["info", "-f", "vmdk", "--output=json", image.path])
    }

    @Test("a VMDK whose only extent is the file itself is accepted")
    func singleFileVMDK() throws {
        let image = try preparedVMDK()
        defer { image.remove() }
        for createType in ["monolithicSparse", "streamOptimized"] {
            let size = try ImportedImageInspection.requireSelfContained(
                report(createType: createType, extents: [image.path]), image: image)
            #expect(size == 4096)
        }
    }

    @Test("a VMDK that reads any other file is refused")
    func vmdkReachingOtherFiles() throws {
        let image = try preparedVMDK()
        defer { image.remove() }
        let reports = [
            try report(createType: "monolithicSparse", extents: ["/etc/shadow"]),
            try report(createType: "monolithicSparse", extents: [image.path, "/etc/shadow"]),
            try report(createType: "monolithicFlat", extents: [image.path]),
            try report(createType: "monolithicSparse", extents: [image.path], backing: "/etc/shadow"),
            // Nothing shows what was opened.
            try report(createType: "monolithicSparse", extents: []),
            Data(#"{"format": "vmdk", "virtual-size": 4096}"#.utf8),
            Data("not json".utf8),
        ]
        for report in reports {
            #expect(throws: StorageBackendError.self) {
                try ImportedImageInspection.requireSelfContained(report, image: image)
            }
        }
    }
}

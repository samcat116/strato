import Testing
import Foundation
import StratoShared
@testable import App

@Suite("Image hypervisor compatibility")
struct ImageCompatibilityTests {

    private func makeImage(architecture: CPUArchitecture) -> Image {
        let image = Image(
            name: "img",
            description: "",
            projectID: UUID(),
            architecture: architecture,
            uploadedByID: UUID()
        )
        image.id = UUID()
        return image
    }

    private func artifact(
        _ kind: ArtifactKind, arch: CPUArchitecture, format: ImageFormat? = nil
    ) -> ImageArtifact {
        ImageArtifact(
            imageID: UUID(),
            kind: kind,
            format: format,
            architecture: arch,
            filename: kind.protocolValue,
            size: 1,
            checksum: String(repeating: "c", count: 64),
            storagePath: "p"
        )
    }

    @Test(
        "An image runs on the hypervisors its artifacts of its own architecture can boot",
        arguments: [
            ([.diskImage], .x86_64, .x86_64, [.qemu, .appleVirtualization]),
            ([.kernel, .rootfs], .arm64, .arm64, [.firecracker]),
            ([.diskImage, .kernel, .rootfs], .x86_64, .x86_64, [.qemu, .firecracker, .appleVirtualization]),
            ([.kernel, .rootfs], .x86_64, .arm64, []),
            ([.kernel], .x86_64, .x86_64, []),
            ([], .x86_64, .x86_64, []),
        ] as [([ArtifactKind], CPUArchitecture, CPUArchitecture, [HypervisorType])])
    func compatibleHypervisors(
        kinds: [ArtifactKind], artifactArchitecture: CPUArchitecture, imageArchitecture: CPUArchitecture,
        expected: [HypervisorType]
    ) {
        let image = makeImage(architecture: imageArchitecture)
        let formats: [ArtifactKind: ImageFormat] = [.diskImage: .qcow2, .rootfs: .raw]
        image.$artifacts.value = kinds.map { artifact($0, arch: artifactArchitecture, format: formats[$0]) }

        #expect(image.compatibleHypervisors() == Set(expected))
        for hypervisor in [HypervisorType.qemu, .firecracker, .appleVirtualization] {
            #expect(image.isUsable(by: hypervisor) == expected.contains(hypervisor), "\(hypervisor)")
        }
        if expected.contains(.appleVirtualization) {
            #expect(image.usableBootArtifact(for: .appleVirtualization)?.kind == .diskImage)
        }
    }

    @Test(
        "Both responses report progress from whichever Firecracker artifact is downloading",
        arguments: [ArtifactKind.kernel, .rootfs])
    func responsesReportActiveDownload(active: ArtifactKind) throws {
        let image = makeImage(architecture: .arm64)
        image.status = .downloading
        let artifacts = [artifact(.kernel, arch: .arm64), artifact(.rootfs, arch: .arm64, format: .raw)]
        let chosen = try #require(artifacts.first { $0.kind == active })
        chosen.status = .downloading
        chosen.downloadProgress = 37
        image.$artifacts.value = artifacts

        #expect(ImageStatusResponse(from: image).downloadProgress == 37)
        #expect(ImageStatusResponse(from: image).errorMessage == nil)
        #expect(ImageResponse(from: image).downloadProgress == 37)
        #expect(ImageResponse(from: image).errorMessage == nil)
    }

    @Test(
        "Both responses report the error of whichever Firecracker artifact failed",
        arguments: [ArtifactKind.kernel, .rootfs])
    func responsesReportActiveError(active: ArtifactKind) throws {
        let image = makeImage(architecture: .arm64)
        image.status = .error
        let artifacts = [artifact(.kernel, arch: .arm64), artifact(.rootfs, arch: .arm64, format: .raw)]
        let chosen = try #require(artifacts.first { $0.kind == active })
        chosen.status = .error
        chosen.errorMessage = "artifact import failed"
        image.$artifacts.value = artifacts

        #expect(ImageStatusResponse(from: image).errorMessage == "artifact import failed")
        #expect(ImageStatusResponse(from: image).downloadProgress == nil)
        #expect(ImageResponse(from: image).errorMessage == "artifact import failed")
        #expect(ImageResponse(from: image).downloadProgress == nil)
    }
}

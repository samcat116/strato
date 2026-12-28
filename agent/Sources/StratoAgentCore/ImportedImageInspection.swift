import Foundation
import StratoShared

/// How both storage backends ask `qemu-img` about an image a tenant supplied.
///
/// The format is never probed: `ImportedDiskImageValidation` already decided
/// it from the file's own signature, and `qemu-img` is told it with `-f`. What
/// `qemu-img` then reports is checked for anything that lives outside the
/// file, because a conversion copies whatever an image points at, and the
/// agent can read every other tenant's volume (STR-481).
enum ImportedImageInspection {
    static func arguments(for image: ImportedDiskImageValidation.PreparedImage) -> [String] {
        ["info", "-f", image.format.rawValue, "--output=json", image.path]
    }

    /// The image's virtual size, once `qemu-img info`'s report shows that the
    /// image is one file and nothing else.
    static func requireSelfContained(
        _ report: Data, image: ImportedDiskImageValidation.PreparedImage
    ) throws -> Int64 {
        guard let object = try? JSONSerialization.jsonObject(with: report) as? [String: Any],
            let virtualSize = (object["virtual-size"] as? NSNumber)?.int64Value
        else {
            throw StorageBackendError.createFailed("qemu-img info returned malformed JSON")
        }
        guard object["backing-filename"] == nil, object["full-backing-filename"] == nil else {
            throw refused("it is built on another file")
        }
        guard image.format == .vmdk else { return virtualSize }

        // A VMDK may keep its data in other files, which it names itself.
        // Only the kinds that are whole in one file are taken, and only when
        // every extent `qemu-img` opened is that file. A report without the
        // extents is refused too: nothing then shows what was opened.
        let details = (object["format-specific"] as? [String: Any])?["data"] as? [String: Any]
        let extents = details?["extents"] as? [[String: Any]] ?? []
        let own = URL(fileURLWithPath: image.path).standardizedFileURL.path
        guard ["monolithicSparse", "streamOptimized"].contains(details?["create-type"] as? String ?? ""),
            !extents.isEmpty,
            extents.allSatisfy({ extent in
                (extent["filename"] as? String).map { URL(fileURLWithPath: $0).standardizedFileURL.path } == own
            })
        else {
            throw refused("only a single-file VMDK (monolithicSparse or streamOptimized) can be imported")
        }
        return virtualSize
    }

    private static func refused(_ reason: String) -> StorageBackendError {
        .createFailed("Image import validation failed: \(reason)")
    }
}

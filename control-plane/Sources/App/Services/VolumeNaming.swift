import Foundation
import StratoShared
import Vapor

/// Pure helpers for volume request parsing and device naming, extracted from
/// `VolumeController` so they can be unit-tested without a database.
struct VolumeNaming {
    /// Parses the optional format string, defaulting to `.qcow2`.
    static func parseFormat(_ raw: String?) throws -> VolumeFormat {
        guard let raw else { return .qcow2 }
        guard let format = VolumeFormat(rawValue: raw) else {
            throw Abort(.badRequest, reason: "Invalid format '\(raw)'. Must be 'qcow2' or 'raw'")
        }
        return format
    }

    /// Parses the optional volume-type string, defaulting to `.data`.
    static func parseVolumeType(_ raw: String?) throws -> VolumeType {
        guard let raw else { return .data }
        guard let type = VolumeType(rawValue: raw) else {
            throw Abort(.badRequest, reason: "Invalid volume type '\(raw)'. Must be 'boot' or 'data'")
        }
        return type
    }

    /// Computes the next `disk<N>` device name given the device names already in use.
    /// Names that don't match the `disk<number>` shape are ignored; numbering starts
    /// at `disk0`.
    ///
    /// One past the highest `disk<N>` rather than the lowest free slot, so a name
    /// a detach freed is not immediately handed to a different volume — a guest's
    /// `/dev/disk/by-id` link and the operator's memory both outlive the
    /// attachment. The result is free by construction, and
    /// `VolumeAttachmentService.claim`'s uniqueness check is what covers a name
    /// that is not of this shape.
    ///
    /// Callers choose names too, so the highest number can be `Int.max`, which
    /// has no successor. The lowest free slot is used then: adding one would
    /// trap and take the whole process down (STR-521).
    static func nextDeviceName(existingDeviceNames: [String?]) -> VolumeDeviceName {
        var maxDiskNum = -1
        for name in existingDeviceNames {
            if let deviceName = name,
                deviceName.hasPrefix("disk"),
                let numStr = deviceName.dropFirst(4).description.components(
                    separatedBy: CharacterSet.decimalDigits.inverted
                ).first,
                let num = Int(numStr)
            {
                maxDiskNum = max(maxDiskNum, num)
            }
        }
        let (next, overflowed) = maxDiskNum.addingReportingOverflow(1)
        guard overflowed else { return .disk(next) }

        let taken = Set(existingDeviceNames.compactMap { $0 })
        var slot = 0
        while taken.contains(VolumeDeviceName.disk(slot).rawValue) {
            slot += 1
        }
        return .disk(slot)
    }
}

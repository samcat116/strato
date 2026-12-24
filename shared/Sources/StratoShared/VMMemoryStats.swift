import Foundation
import SwiftProtobuf

/// Guest memory usage for one VM, as reported by its virtio-balloon device's
/// guest statistics (issue #567), attached to the VM's `ObservedVMState` on the
/// agent → control-plane observed-state report.
///
/// Best-effort and informational, exactly like `GuestInfo`: the balloon stats
/// come from the *guest's* virtio_balloon driver, so the whole struct is absent
/// (`ObservedVMState.memoryStats == nil`) for VMs whose guest lacks the driver,
/// is still booting, or hasn't answered a stats poll yet — absence must never be
/// read as "zero memory used". Nothing keys convergence or scheduling on these
/// values today; they are the observability groundwork for reclaim/overcommit
/// policy later.
public typealias VMMemoryStats = Strato_Agent_V1_VMMemoryStats
extension Strato_Agent_V1_VMMemoryStats {

    public init(
        totalBytes: Int64,
        availableBytes: Int64,
        balloonActualBytes: Int64? = nil
    ) {
        self.init()
        self._jsonTotalBytes = totalBytes
        self._jsonAvailableBytes = availableBytes
        self._jsonBalloonActualBytes = balloonActualBytes
    }

}

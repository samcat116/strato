import Foundation
import SwiftProtobuf

/// Generation-authorized enforcement and accounting captured with the SAME
/// observed report's net resources. Absence is unknown, never acknowledgement.
public typealias ResourceEnforcementSnapshot = Strato_Agent_V1_ResourceEnforcementSnapshot
extension Strato_Agent_V1_ResourceEnforcementSnapshot {

    public init(
        agentBootID: UUID, sequence: Int64, sampledAt: Date, inventoryComplete: Bool,
        acknowledgements: [WorkloadEnforcementAcknowledgement]
    ) {
        self.init()
        self._jsonAgentBootID = agentBootID
        self._jsonSequence = sequence
        self._jsonSampledAt = sampledAt
        self._jsonInventoryComplete = inventoryComplete
        self._jsonAcknowledgements = acknowledgements
    }

}

/// Certifies successful guarded backend convergence AND exactly-once inclusion
/// of accountedReservation in this report's capacity arithmetic. File sampling
/// alone cannot create this acknowledgement; the producer owns generation and
/// boundary validation. Desired limits describe this applied snapshot/grant.
public typealias WorkloadEnforcementAcknowledgement = Strato_Agent_V1_WorkloadEnforcementAcknowledgement
extension Strato_Agent_V1_WorkloadEnforcementAcknowledgement {

    public init(
        kind: WorkloadKind, workloadId: UUID, appliedGeneration: Int64,
        resourceClass: WorkloadResourceClassSnapshot, backend: WorkloadResourceClassBackend,
        accountedReservation: WorkloadAdmittedReservation, runtimeGuestBytes: Int64, pageSizeBytes: Int64,
        desiredLimits: WorkloadRuntimeLimits, appliedLimits: WorkloadRuntimeLimits,
        cpuQuotaUnlimited: Bool, ownershipVerified: Bool
    ) {
        self.init()
        self._jsonKind = kind
        self._jsonWorkloadId = workloadId
        self._jsonAppliedGeneration = appliedGeneration
        self._jsonResourceClass = resourceClass
        self._jsonBackend = backend
        self._jsonAccountedReservation = accountedReservation
        self._jsonRuntimeGuestBytes = runtimeGuestBytes
        self._jsonPageSizeBytes = pageSizeBytes
        self._jsonDesiredLimits = desiredLimits
        self._jsonAppliedLimits = appliedLimits
        self._jsonCpuQuotaUnlimited = cpuQuotaUnlimited
        self._jsonOwnershipVerified = ownershipVerified
    }

}

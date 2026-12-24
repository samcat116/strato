import Foundation
import StratoShared

/// Local runtime evidence pending coordinated STR-266/267 wire allocation.
/// This is not a parallel class model: desire and target use the canonical
/// shared runtime limits. Matching file values alone never acknowledge ownership.
public struct WorkloadResourceLimitsEvidence: Codable, Sendable, Equatable {
    public let desired: WorkloadRuntimeLimits
    public let ownedCgroupPath: String?
    public let alignedTarget: WorkloadRuntimeLimits?
    public let appliedMemoryHighBytes: ResourceTelemetryValue
    public let appliedMemoryMaxBytes: ResourceTelemetryValue
    public let memoryHighUnlimited: ResourceTelemetryFlag
    public let memoryMaxUnlimited: ResourceTelemetryFlag
    public let appliedCPUWeight: ResourceTelemetryValue
    public let cpuQuotaUnlimited: ResourceTelemetryFlag
    public let ownershipVerified: ResourceTelemetryFlag
    public let controlsMatchTarget: ResourceTelemetryFlag
    public let enforcementAcknowledged: ResourceTelemetryFlag

    public static func sample(
        limits: BurstableResourceLimits, boundary: BurstableCgroupBoundary?, pageSize: Int64,
        ownershipVerified: Bool? = nil,
        readFile: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }
    ) -> Self {
        let target = try? limits.desired.aligned(pageSizeBytes: pageSize)
        let readback = boundary.flatMap { BurstableCgroupReadback.sample(boundary: $0, readFile: readFile) }
        let owned = readback == nil ? nil : boundary
        func raw(_ field: String) -> String? {
            guard let owned else { return nil }
            let path = field.hasPrefix("memory.") ? owned.memoryPath : owned.rootPath
            return readFile(path + "/" + field)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func value(_ field: String) -> ResourceTelemetryValue {
            guard let text = raw(field), let number = Int64(text), number >= 0 else { return .unavailable }
            return .available(number)
        }
        func unlimited(_ field: String) -> ResourceTelemetryFlag {
            guard let text = raw(field) else { return .unavailable }
            if text == "max" { return .available(true) }
            guard let number = Int64(text), number >= 0 else { return .unavailable }
            return .available(false)
        }
        let high = value("memory.high")
        let maximum = value("memory.max")
        let weight = value("cpu.weight")
        let highUnlimited = unlimited("memory.high")
        let maximumUnlimited = unlimited("memory.max")
        let quota = readback?.cpuQuotaUnlimited
        let quotaFlag = quota.map(ResourceTelemetryFlag.available) ?? .unavailable
        let ownershipFlag = ownershipVerified.map(ResourceTelemetryFlag.available) ?? .unavailable
        let match: ResourceTelemetryFlag
        if target != nil,
            (highUnlimited.hasValue && highUnlimited.value) || (maximumUnlimited.hasValue && maximumUnlimited.value)
                || quota == false
        {
            match = .available(false)
        } else if let target, high.hasValue, maximum.hasValue, weight.hasValue,
            highUnlimited.hasValue && !highUnlimited.value, maximumUnlimited.hasValue && !maximumUnlimited.value,
            quota == true
        {
            match = .available(
                high.value == target.memoryHighBytes && maximum.value == target.memoryMaxBytes
                    && weight.value == Int64(target.cpuWeight))
        } else {
            match = .unavailable
        }
        let acknowledged: ResourceTelemetryFlag
        if ownershipVerified == false || (match.hasValue && !match.value) {
            acknowledged = .available(false)
        } else if ownershipVerified == true, match.hasValue, match.value {
            acknowledged = .available(true)
        } else {
            acknowledged = .unavailable
        }
        return Self(
            desired: limits.desired, ownedCgroupPath: ownershipVerified == true ? owned?.rootPath : nil,
            alignedTarget: target,
            appliedMemoryHighBytes: high, appliedMemoryMaxBytes: maximum,
            memoryHighUnlimited: highUnlimited, memoryMaxUnlimited: maximumUnlimited,
            appliedCPUWeight: weight, cpuQuotaUnlimited: quotaFlag, ownershipVerified: ownershipFlag,
            controlsMatchTarget: match, enforcementAcknowledged: acknowledged)
    }
}

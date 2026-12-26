import StratoShared

/// What a host's CPU types are built on (STR-413).
public enum CPUTypeBasis: Sendable, Equatable, CaseIterable {
    case intel
    case amd
    /// Plain QEMU emulation. It implements the instructions of a level but not
    /// the hardware's extras, and there is no real CPU to protect a guest from.
    case emulated

    /// Nil on a host whose vendor Strato defines no portable levels for.
    ///
    /// - Parameter vendorID: `vendor_id` from `/proc/cpuinfo`.
    public init?(accelerator: DomainAccelerator, vendorID: String?) {
        switch (accelerator, vendorID) {
        case (.tcg, _): self = .emulated
        case (.kvm, "GenuineIntel"): self = .intel
        case (.kvm, "AuthenticAMD"): self = .amd
        default: return nil
        }
    }

    /// The vendor libvirt lists this basis' own CPU models under. An emulator
    /// runs the models of any vendor.
    public var modelVendor: String? {
        switch self {
        case .intel: return "Intel"
        case .amd: return "AMD"
        case .emulated: return nil
        }
    }
}

/// The definition of a portable CPU level: a QEMU model, and an explicit answer
/// for every feature of it and every feature added to it.
///
/// **A released definition never changes.** VMs on it would come back from a
/// stop with a different CPU, and could no longer move between a host with the
/// old list and one with the new. Add a `VMCPUType.PortableLevel` instead.
/// `PortableCPUTests` pins the lists.
///
/// ## Why the lists are explicit
///
/// QEMU never changes a released model, but libvirt's idea of the same model
/// lacks features that QEMU's has. libvirt only checks a host for what it knows
/// of, so a feature it doesn't know could be on in a guest on one host and
/// silently off on the next.
///
/// ## Why Intel and AMD differ
///
/// The instructions of a level are the same on both. The base model and the
/// features against speculative execution attacks are the vendor's own: a guest
/// kernel picks its mitigations by vendor, family and model, so on a made-up
/// CPU such as `qemu64` it would leave some of them out. Nothing is lost by it,
/// because a running guest can't move between vendors anyway.
///
/// Nested virtualization is off at every level.
public struct PortableCPU: Sendable, Equatable {
    /// The QEMU model the level starts from.
    public let model: String
    public let required: [String]
    public let disabled: [String]

    public static func definition(_ level: VMCPUType.PortableLevel, on basis: CPUTypeBasis) -> PortableCPU {
        switch (basis, level) {
        case (.intel, .v2):
            return PortableCPU(model: "Westmere-IBRS", required: common + intel, disabled: [])
        case (.intel, .v3):
            return PortableCPU(model: "Haswell-noTSX-IBRS", required: common + intel + intelV3, disabled: [])
        case (.intel, .v4):
            return PortableCPU(
                model: "Skylake-Server-noTSX-IBRS",
                required: common + intel + intelV3 + avx512 + [
                    "3dnowprefetch", "adx", "rdseed", "smap", "xgetbv1", "xsavec",
                ],
                // Not in every Intel CPU that has the level.
                disabled: ["clwb", "pku"])
        case (.amd, .v2):
            return PortableCPU(model: "EPYC-IBPB", required: common + amd, disabled: amdV3 + amdOff)
        case (.amd, .v3):
            return PortableCPU(model: "EPYC-IBPB", required: common + amd + amdV3, disabled: amdOff)
        case (.amd, .v4):
            return PortableCPU(
                model: "EPYC-Genoa", required: common + amd + amdV3 + avx512 + amdV4,
                // Desktop CPUs of the same generation have neither `la57` nor `pcid`.
                disabled: amdOff + ["invpcid", "la57", "no-nested-data-bp", "pcid", "svme-addr-chk", "vnmi"])
        case (.emulated, .v2):
            return PortableCPU(model: "qemu64", required: emulatedV2, disabled: emulatedOff)
        case (.emulated, .v3):
            return PortableCPU(model: "qemu64", required: emulatedV2 + emulatedV3, disabled: emulatedOff)
        case (.emulated, .v4):
            return PortableCPU(model: "qemu64", required: emulatedV2 + emulatedV3 + avx512, disabled: emulatedOff)
        }
    }

    // MARK: - Hardware

    /// x86-64-v2, AES, and what KVM provides on any host.
    private static let common = [
        "aes", "apic", "arat", "clflush", "cmov", "cx16", "cx8", "de", "fpu", "fxsr", "lahf_lm", "lm", "mca", "mce",
        "mmx", "msr", "mtrr", "nx", "pae", "pat", "pclmuldq", "pge", "pni", "popcnt", "pse", "pse36", "sep", "sse",
        "sse2", "sse4.1", "sse4.2", "ssse3", "syscall", "tsc", "tsc-deadline", "tsc_adjust", "vme", "x2apic",
    ]
    private static let avx512 = ["avx512bw", "avx512cd", "avx512dq", "avx512f", "avx512vl"]

    /// `pcid` keeps page table isolation cheap; the others are mitigations.
    private static let intel = ["pcid", "spec-ctrl", "ssbd", "stibp"]
    private static let intelV3 = [
        "abm", "avx", "avx2", "bmi1", "bmi2", "erms", "f16c", "fma", "fsgsbase", "invpcid", "md-clear", "movbe",
        "pdpe1gb", "rdrand", "rdtscp", "smep", "xsave", "xsaveopt",
    ]

    /// `ibpb` and `virt-ssbd` are the mitigations every Zen generation has.
    private static let amd = [
        "3dnowprefetch", "abm", "cr8legacy", "fxsr_opt", "ibpb", "misalignsse", "mmxext", "osvw", "pdpe1gb",
        "rdtscp", "sse4a", "virt-ssbd",
    ]
    private static let amdV3 = [
        "adx", "avx", "avx2", "bmi1", "bmi2", "clflushopt", "f16c", "fma", "fsgsbase", "movbe", "rdrand", "rdseed",
        "sha-ni", "smap", "smep", "xgetbv1", "xsave", "xsavec", "xsaveopt",
    ]
    /// Zen 4 is the first AMD generation with the level, so it is the baseline.
    private static let amdV4 = [
        "amd-psfd", "amd-ssbd", "amd-stibp", "auto-ibrs", "avx512-bf16", "avx512-vpopcntdq", "avx512bitalg",
        "avx512ifma", "avx512vbmi", "avx512vbmi2", "avx512vnni", "clwb", "clzero", "erms", "fsrm", "gfni", "ibrs",
        "lfence-always-serializing", "null-sel-clr-base", "perfctr_core", "pku", "rdpid", "stibp-always-on", "umip",
        "vaes", "vpclmulqdq", "wbnoinvd", "xsaveerptr", "xsaves",
    ]
    /// libvirt never counts `topoext` as something a host has, so requiring it
    /// would rule out every host.
    private static let amdOff = ["monitor", "npt", "nrip-save", "svm", "topoext"]

    // MARK: - Emulation

    private static let emulatedV2 = [
        "aes", "cx16", "lahf_lm", "pclmuldq", "pni", "popcnt", "sse4.1", "sse4.2", "ssse3",
    ]
    private static let emulatedV3 = [
        "abm", "avx", "avx2", "bmi1", "bmi2", "f16c", "fma", "movbe", "rdrand", "xsave",
    ]
    private static let emulatedOff = ["svm"]
}

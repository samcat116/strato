import StratoShared
import Testing

@Suite("VM CPU type names")
struct VMCPUTypeTests {
    @Test("every kind of name reads back as itself")
    func roundTrip() {
        #expect(VMCPUType(rawValue: "host") == .host)
        #expect(VMCPUType(rawValue: "x86-64-v3") == .portable(.v3))
        #expect(VMCPUType(rawValue: "Skylake-Server-noTSX-IBRS") == .model("Skylake-Server-noTSX-IBRS"))
        #expect(VMCPUType(rawValue: "Opteron_G3") == .model("Opteron_G3"))
        for name in ["host", "x86-64-v2", "EPYC-Milan"] { #expect(VMCPUType(rawValue: name)?.rawValue == name) }
    }

    @Test(
        "a misspelled level and anything that isn't a name are refused",
        arguments: [
            "", "Host", "x86-64-v9", "X86-64-V3", "x86-64", "-EPYC", "EPYC Milan", "EPYC'/>", "EPYC,+svm", "é",
            String(repeating: "a", count: 65),
        ])
    func refused(_ name: String) {
        #expect(VMCPUType(rawValue: name) == nil)
    }
}

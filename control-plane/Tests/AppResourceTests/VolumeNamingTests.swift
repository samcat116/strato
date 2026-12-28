import StratoShared
import Testing
import Vapor
@testable import App

@Suite("VolumeNaming Tests")
struct VolumeNamingTests {

    // MARK: - Device naming

    @Test("nextDeviceName starts at disk0 when nothing is attached")
    func testNextDeviceNameEmpty() {
        #expect(VolumeNaming.nextDeviceName(existingDeviceNames: []).rawValue == "disk0")
        #expect(VolumeNaming.nextDeviceName(existingDeviceNames: [nil, nil]).rawValue == "disk0")
    }

    @Test("nextDeviceName picks one past the highest existing disk number")
    func testNextDeviceNameIncrements() {
        #expect(VolumeNaming.nextDeviceName(existingDeviceNames: ["disk0"]).rawValue == "disk1")
        #expect(VolumeNaming.nextDeviceName(existingDeviceNames: ["disk0", "disk2", "disk1"]).rawValue == "disk3")
    }

    @Test("nextDeviceName ignores names that don't match the disk<N> shape")
    func testNextDeviceNameIgnoresNonMatching() {
        #expect(VolumeNaming.nextDeviceName(existingDeviceNames: ["cdrom", "vda", nil]).rawValue == "disk0")
        #expect(VolumeNaming.nextDeviceName(existingDeviceNames: ["disk5", "sda", "cdrom"]).rawValue == "disk6")
    }

    @Test("nextDeviceName uses the lowest free slot when the highest number has no successor")
    func testNextDeviceNameAtIntegerLimit() {
        let highest = "disk\(Int.max)"
        #expect(VolumeDeviceName.isValid(highest))
        #expect(VolumeNaming.nextDeviceName(existingDeviceNames: [highest]).rawValue == "disk0")
        #expect(
            VolumeNaming.nextDeviceName(existingDeviceNames: ["disk0", highest, "disk1", "disk3"]).rawValue == "disk2")
    }

    @Test("nextDeviceName stays free while attaches cross the integer limit")
    func testNextDeviceNameAcrossIntegerLimit() {
        var names = ["disk0", "disk\(Int.max - 1)"]
        for _ in 0..<4 {
            let next = VolumeNaming.nextDeviceName(existingDeviceNames: names).rawValue
            #expect(!names.contains(next))
            names.append(next)
        }
        #expect(names.suffix(4) == ["disk\(Int.max)", "disk1", "disk2", "disk3"])
    }

    @Test("nextDeviceName ignores numbers too large to represent")
    func testNextDeviceNameIgnoresUnrepresentableNumbers() {
        let names = ["disk1", "disk9223372036854775808"]
        #expect(VolumeNaming.nextDeviceName(existingDeviceNames: names).rawValue == "disk2")
    }

    @Test("A generated name is always one a hypervisor accepts")
    func testGeneratedNamesAreValid() {
        // The generator is non-failable, so this is the check that keeps it
        // honest as `VolumeDeviceName`'s rules move.
        for index in [0, 1, 9, 10, 999] {
            #expect(VolumeDeviceName.isValid(VolumeDeviceName.disk(index).rawValue))
        }
    }

    // MARK: - Format parsing

    @Test("parseFormat defaults to qcow2 and parses valid values")
    func testParseFormat() throws {
        #expect(try VolumeNaming.parseFormat(nil) == .qcow2)
        #expect(try VolumeNaming.parseFormat("qcow2") == .qcow2)
        #expect(try VolumeNaming.parseFormat("raw") == .raw)
    }

    @Test("parseFormat rejects invalid values")
    func testParseFormatInvalid() {
        #expect(throws: Abort.self) {
            try VolumeNaming.parseFormat("vmdk")
        }
    }

    // MARK: - Volume-type parsing

    @Test("parseVolumeType defaults to data and parses valid values")
    func testParseVolumeType() throws {
        #expect(try VolumeNaming.parseVolumeType(nil) == .data)
        #expect(try VolumeNaming.parseVolumeType("boot") == .boot)
        #expect(try VolumeNaming.parseVolumeType("data") == .data)
    }

    @Test("parseVolumeType rejects invalid values")
    func testParseVolumeTypeInvalid() {
        #expect(throws: Abort.self) {
            try VolumeNaming.parseVolumeType("swap")
        }
    }
}

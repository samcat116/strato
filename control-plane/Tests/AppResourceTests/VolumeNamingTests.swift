import StratoShared
import Testing
import Vapor
@testable import App

@Suite("VolumeNaming Tests")
struct VolumeNamingTests {

    // MARK: - Device naming

    @Test(
        "nextDeviceName picks one past the highest disk<N>, ignoring other names and unrepresentable numbers",
        arguments: [
            ([], "disk0"),
            ([nil, nil], "disk0"),
            (["disk0"], "disk1"),
            (["disk0", "disk2", "disk1"], "disk3"),
            (["cdrom", "vda", nil], "disk0"),
            (["disk5", "sda", "cdrom"], "disk6"),
            (["disk1", "disk9223372036854775808"], "disk2"),
        ] as [([String?], String)])
    func testNextDeviceName(existing: [String?], next: String) {
        #expect(VolumeNaming.nextDeviceName(existingDeviceNames: existing).rawValue == next)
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

    @Test("A generated name is always one a hypervisor accepts")
    func testGeneratedNamesAreValid() {
        // The generator is non-failable, so this is the check that keeps it
        // honest as `VolumeDeviceName`'s rules move.
        for index in [0, 1, 9, 10, 999] {
            #expect(VolumeDeviceName.isValid(VolumeDeviceName.disk(index).rawValue))
        }
    }

    // MARK: - Format parsing

    @Test("parseFormat defaults to qcow2 and parses only valid values")
    func testParseFormat() throws {
        #expect(try VolumeNaming.parseFormat(nil) == .qcow2)
        #expect(try VolumeNaming.parseFormat("qcow2") == .qcow2)
        #expect(try VolumeNaming.parseFormat("raw") == .raw)
        #expect(throws: Abort.self) { try VolumeNaming.parseFormat("vmdk") }
    }

    // MARK: - Volume-type parsing

    @Test("parseVolumeType defaults to data and parses only valid values")
    func testParseVolumeType() throws {
        #expect(try VolumeNaming.parseVolumeType(nil) == .data)
        #expect(try VolumeNaming.parseVolumeType("boot") == .boot)
        #expect(try VolumeNaming.parseVolumeType("data") == .data)
        #expect(throws: Abort.self) { try VolumeNaming.parseVolumeType("swap") }
    }
}

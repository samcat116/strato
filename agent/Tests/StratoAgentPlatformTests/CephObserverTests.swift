import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Looking at a Ceph cluster that Strato doesn't run")
struct CephObserverTests {
    private let commands = RecordingExecutor()
    private let clock = ManualClock()
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("observer-\(UUID())").path
    private let desired = DesiredCephObserver(
        clusterId: UUID(), fsid: UUID(), monEndpoints: ["v2:10.0.0.1:3300", "v2:[fd00::1]:3300"],
        clientName: "client.observer", keyring: "[client.observer]\n\tkey = secret\n")

    private var observer: CephObserver {
        commands.result = ProcessResult(
            terminationStatus: 0, standardOutput: CephSamples.status, standardError: Data())
        return CephObserver(
            executor: commands, directory: directory, now: { [clock] in clock.now }, logger: Logger(label: "test"))
    }

    @Test("The cluster is asked with the operator's identity, once a minute")
    func look() async throws {
        let observer = observer
        await observer.apply(desired)
        await observer.settle()
        let observed = try #require(await observer.observed)
        #expect(observed.clusterID == desired.clusterID)
        #expect(observed.status.capacityBytes == 1000)
        #expect(commands.calls.count == 1)
        #expect(commands.calls[0].contains("client.observer"))
        #expect(!commands.calls[0].joined().contains("secret"))
        let config = try String(contentsOfFile: directory + "/ceph.conf", encoding: .utf8)
        #expect(config.contains("mon_host = [v2:10.0.0.1:3300],[v2:[fd00::1]:3300]\n"))
        #expect(config.contains("fsid = \(desired.fsid.lowercased())\n"))

        await observer.apply(desired)
        await observer.settle()
        #expect(commands.calls.count == 1)
        clock.advance(by: .seconds(61))
        await observer.apply(desired)
        await observer.settle()
        #expect(commands.calls.count == 2)
    }

    @Test("A cluster that doesn't answer is reported as such, and not as it was before")
    func failure() async throws {
        let observer = observer
        await observer.apply(desired)
        await observer.settle()
        commands.result = ProcessResult(
            terminationStatus: 1, standardOutput: Data(), standardError: Data("Error connecting to cluster\n".utf8))
        clock.advance(by: .seconds(61))
        await observer.apply(desired)
        await observer.settle()
        let observed = try #require(await observer.observed)
        #expect(!observed.hasStatus)
        #expect(observed.lastError == "ceph status failed: Error connecting to cluster")
    }

    @Test("When another host looks, nothing is reported and the keyring is gone")
    func stop() async throws {
        let observer = observer
        await observer.apply(desired)
        await observer.settle()
        #expect(FileManager.default.fileExists(atPath: directory + "/keyring"))
        await observer.apply(nil)
        #expect(await observer.observed == nil)
        #expect(!FileManager.default.fileExists(atPath: directory))
    }
}

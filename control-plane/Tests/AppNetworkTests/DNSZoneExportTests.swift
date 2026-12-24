import AppTestSupport
import Fluent
import Foundation
import SQLKit
import StratoShared
import Testing
import Vapor

@testable import App

/// Zone files for outside clients, from the rows they are rendered from to the
/// directory CoreDNS reads (STR-427, ADR 0016).
@Suite("DNS zone export", .serialized, .postgresFixture)
struct DNSZoneExportTests {
    private static let token = "export-token"

    private struct Fixture {
        let app: Application
        let project: Project

        func zone(_ name: String, on: Bool = true) async throws -> DNSZone {
            let zone = DNSZone(name: name, projectID: try project.requireID())
            zone.inboundEnabled = on
            try await zone.save(on: app.db)
            return zone
        }

        @discardableResult
        func record(
            _ name: String, _ type: DNSRecordType, _ value: String, in zone: DNSZone, view: DNSRecordView = .both
        ) async throws -> DNSRecord {
            let record = DNSRecord(
                zoneID: try zone.requireID(), name: name, type: type, value: value, ttl: 300, view: view)
            try await record.save(on: app.db)
            return record
        }

        /// A VM whose names are derived into `zone`.
        func vm(_ hostname: String, address: String, in zone: DNSZone) async throws -> VM {
            let builder = TestDataBuilder(db: app.db)
            let network = try await builder.createNetwork(name: "net-\(hostname)", project: project)
            network.$primaryDNSZone.id = try zone.requireID()
            try await network.save(on: app.db)
            let vm = try await builder.createVM(name: hostname, project: project)
            vm.hostname = hostname
            try await vm.save(on: app.db)
            let interface = VMNetworkInterface(
                vmID: try vm.requireID(), logicalNetworkID: try network.requireID(),
                macAddress: MACAllocator.generateCandidate().description)
            try await interface.save(on: app.db)
            try await VMInterfaceAddress(
                interfaceID: try interface.requireID(), logicalNetworkID: try network.requireID(),
                family: .ipv4, address: address, prefixLength: 24
            ).save(on: app.db)
            return vm
        }

        func export() async throws -> [String: DNSZoneExport.Zone] {
            let zones = try await DNSZoneExport.current(on: app.db, logger: app.logger).zones
            return Dictionary(uniqueKeysWithValues: zones.map { ($0.name, $0) })
        }
    }

    private func withFixture(token: String? = token, _ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            var environment = ProcessInfo.processInfo.environment
            environment["DNS_EXPORT_TOKEN"] = token
            app.controlPlaneConfiguration = try await ControlPlaneConfiguration.load(
                environmentVariables: environment, for: app.environment)
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Export")
            let project = try await builder.createProject(
                name: "Export", description: "", organization: organization)
            try await test(Fixture(app: app, project: project))
        }
    }

    /// Runs `test` against a listening control plane, and passes a way to stop
    /// it early.
    private func withServer(
        _ fixture: Fixture, _ test: (_ url: String, _ stop: () async -> Void) async throws -> Void
    ) async throws {
        let app = fixture.app
        try await app.server.start(address: .hostname("127.0.0.1", port: 0))
        let outcome: Result<Void, any Error>
        do {
            let port = try #require(app.http.server.shared.localAddress?.port)
            try await test("http://127.0.0.1:\(port)") { await app.server.shutdown() }
            outcome = .success(())
        } catch {
            outcome = .failure(error)
        }
        await app.server.shutdown()
        try outcome.get()
    }

    private func withDirectory(_ test: (DNSZoneFileDirectory) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "dns-export-\(UUID())")
        defer { try? FileManager.default.removeItem(at: url) }
        try await test(DNSZoneFileDirectory(url: url))
    }

    private func eventually(_ what: String, _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("not within 5 seconds: \(what)")
    }

    // MARK: - Contents

    @Test("Only zones that are on are exported, with VM names and their reverse zone")
    func exportsZonesThatAreOn() async throws {
        try await withFixture { fixture in
            let zone = try await fixture.zone("acme.internal")
            let off = try await fixture.zone("private.internal", on: false)
            _ = try await fixture.vm("web", address: "10.9.8.7", in: zone)
            _ = try await fixture.vm("hidden", address: "10.1.1.1", in: off)

            let export = try await fixture.export()
            #expect(Set(export.keys) == ["acme.internal", "8.9.10.in-addr.arpa"])
            #expect(export["acme.internal"]?.contents.contains("web.acme.internal.\t300\tIN\tA\t10.9.8.7") == true)
            #expect(
                export["8.9.10.in-addr.arpa"]?.contents.contains(
                    "7.8.9.10.in-addr.arpa.\t300\tIN\tPTR\tweb.acme.internal.")
                    == true)
            let serial = try #require(export["acme.internal"]?.serial)
            #expect(export["acme.internal"]?.contents.contains("(\(serial) 300 60 604800 30 )") == true)
        }
    }

    @Test("Records for the external view are left out, and a hand-made reverse zone is exported")
    func leavesOutExternalRecords() async throws {
        try await withFixture { fixture in
            let zone = try await fixture.zone("acme.internal")
            let reverse = try await fixture.zone("2.0.192.in-addr.arpa")
            try await fixture.record("public", .a, "203.0.113.1", in: zone, view: .external)
            try await fixture.record("private", .a, "10.0.0.1", in: zone, view: .internal)
            try await fixture.record("5", .ptr, "printer.acme.internal", in: reverse)

            let export = try await fixture.export()
            #expect(export["acme.internal"]?.contents.contains("private.acme.internal.") == true)
            #expect(export["acme.internal"]?.contents.contains("public.acme.internal.") == false)
            #expect(export["2.0.192.in-addr.arpa"]?.contents.contains("5.2.0.192.in-addr.arpa.") == true)
        }
    }

    // MARK: - Serials

    @Test("A serial moves only when its zone changes, and never backwards")
    func serialsOnlyIncrease() async throws {
        try await withFixture { fixture in
            let zone = try await fixture.zone("acme.internal")
            _ = try await fixture.zone("other.internal")
            let first = try await fixture.export()
            #expect(try await fixture.export() == first)

            let record = try await fixture.record("www", .a, "10.0.0.1", in: zone)
            let second = try await fixture.export()
            #expect(try #require(second["acme.internal"]?.serial) > #require(first["acme.internal"]?.serial))
            #expect(second["other.internal"] == first["other.internal"])

            // Off and on again, with the zone back to its first contents.
            try await record.delete(on: fixture.app.db)
            zone.inboundEnabled = false
            try await zone.save(on: fixture.app.db)
            #expect(try await fixture.export()["acme.internal"] == nil)
            zone.inboundEnabled = true
            try await zone.save(on: fixture.app.db)
            let third = try await fixture.export()
            #expect(try #require(third["acme.internal"]?.serial) > #require(second["acme.internal"]?.serial))
        }
    }

    @Test("A serial ahead of the clock still moves forward by one")
    func serialAheadOfClock() async throws {
        try await withFixture { fixture in
            let zone = try await fixture.zone("acme.internal")
            _ = try await fixture.export()
            let sql = try #require(fixture.app.db as? any SQLDatabase)
            try await sql.raw("UPDATE dns_zone_serials SET serial = 4000000000").run()
            try await fixture.record("www", .a, "10.0.0.1", in: zone)
            #expect(try await fixture.export()["acme.internal"]?.serial == 4_000_000_001)
        }
    }

    @Test("A zone that was off gets a new serial, even with its old contents and a restored serial")
    func turningOnAgainAfterRestore() async throws {
        try await withFixture { fixture in
            let zone = try await fixture.zone("acme.internal")
            let served = try #require(try await fixture.export()["acme.internal"]?.serial)

            // The backup has the zone off, with an older serial for the same contents.
            let sql = try #require(fixture.app.db as? any SQLDatabase)
            try await sql.raw("UPDATE dns_zone_serials SET serial = serial - 1000").run()
            zone.inboundEnabled = false
            try await zone.save(on: fixture.app.db)
            #expect(try await fixture.export().isEmpty)

            zone.inboundEnabled = true
            try await zone.save(on: fixture.app.db)
            #expect(try #require(try await fixture.export()["acme.internal"]?.serial) >= served)
        }
    }

    @Test("Unchanged zones move above a requested serial, but not far past the clock")
    func serialsAboveFloor() async throws {
        try await withFixture { fixture in
            _ = try await fixture.zone("acme.internal")
            let first = try #require(try await fixture.export()["acme.internal"]?.serial)
            func serial(above floor: UInt32) async throws -> UInt32 {
                let export = try await DNSZoneExport.current(
                    on: fixture.app.db, serialsAbove: floor, logger: fixture.app.logger)
                return try #require(export.zones.first?.serial)
            }
            #expect(try await serial(above: first - 1) == first)
            #expect(try await serial(above: first + 5000) == first + 5001)
            #expect(try await fixture.export()["acme.internal"]?.serial == first + 5001)

            let capped = try await serial(above: .max)
            #expect(capped > first + 86_000 && capped < first + 87_000)
        }
    }

    // MARK: - The endpoint

    @Test("The endpoint is off without a token, and refuses a missing or wrong one")
    func requiresToken() async throws {
        func status(_ fixture: Fixture, bearer: String?) async throws -> HTTPResponseStatus? {
            var status: HTTPResponseStatus?
            try await fixture.app.test(.GET, DNSZoneExportController.path) { request in
                if let bearer { request.headers.bearerAuthorization = .init(token: bearer) }
            } afterResponse: {
                status = $0.status
            }
            return status
        }
        for unset in [nil, ""] as [String?] {
            try await withFixture(token: unset) { fixture in
                let empty = try await status(fixture, bearer: "")
                let set = try await status(fixture, bearer: Self.token)
                #expect([empty, set] == [.notFound, .notFound])
            }
        }
        try await withFixture { fixture in
            let missing = try await status(fixture, bearer: nil)
            let wrong = try await status(fixture, bearer: "wrong")
            let right = try await status(fixture, bearer: Self.token)
            #expect([missing, wrong, right] == [.unauthorized, .unauthorized, .ok])
        }
    }

    @Test("A request whose zones are current ends in 304 at its hold window")
    func expiresUnchanged() async throws {
        try await withFixture { fixture in
            _ = try await fixture.zone("acme.internal")
            fixture.app.desiredStatePollHoldWindow = .milliseconds(200)
            let etag = try await DNSZoneExport.current(on: fixture.app.db, logger: fixture.app.logger).etag
            try await fixture.app.test(.GET, DNSZoneExportController.path) { request in
                request.headers.bearerAuthorization = .init(token: Self.token)
                request.headers.replaceOrAdd(name: .ifNoneMatch, value: etag)
            } afterResponse: { response in
                #expect(response.status == .notModified)
                #expect(response.headers.first(name: .eTag) == etag)
            }
        }
    }

    // MARK: - The doorbell

    @Test("A ring for one agent, or for all, wakes a poll that waits for any")
    func anyRingWakes() async {
        for ringAll in [true, false] {
            let registry = DesiredStatePollRegistry()
            let count = await registry.ringCount
            let deadline = ContinuousClock.now + .seconds(20)
            async let outcome = registry.waitForAnyRing(after: count, until: deadline, limit: 1)
            while await registry.parkedAgentKeys.isEmpty { await Task.yield() }
            if ringAll { await registry.ringAll() } else { await registry.ring(agentKey: "strato.local/agent/a") }
            #expect(await outcome == .parked)
            // The next wait must not sleep through a ring it was not told about.
            #expect(await registry.waitForAnyRing(after: count, until: deadline, limit: 1) == .parked)
            #expect(ContinuousClock.now < deadline - .seconds(10))
        }
    }

    @Test("Removing a deleted VM's row rings the doorbell")
    func reapRings() async throws {
        try await withFixture { fixture in
            let zone = try await fixture.zone("acme.internal")
            let vm = try await fixture.vm("web", address: "10.9.8.7", in: zone)
            let before = await fixture.app.desiredStatePollRegistry.ringCount
            #expect(try await VM.reap(vm, on: fixture.app.db, app: fixture.app))
            #expect(await fixture.app.desiredStatePollRegistry.ringCount > before)
            #expect(try await fixture.export()["acme.internal"]?.contents.contains("web.") == false)
        }
    }

    // MARK: - The exporter

    @Test("The exporter's files follow changes, and outlive the control plane")
    func exporterFollowsChanges() async throws {
        try await withFixture { fixture in
            let app = fixture.app
            let zone = try await fixture.zone("acme.internal")
            let vm = try await fixture.vm("web", address: "10.9.8.7", in: zone)
            let admin = try await TestDataBuilder(db: app.db).createUser(isSystemAdmin: true)
            let apiKey = try await admin.generateAPIKey(on: app.db)

            try await self.withDirectory { directory in
                func contents(_ name: String) -> String? {
                    try? String(contentsOf: directory.url.appending(path: name + ".zone"), encoding: .utf8)
                }
                try FileManager.default.createDirectory(at: directory.url, withIntermediateDirectories: true)
                let unrelated = directory.url.appending(path: "Corefile")
                try Data("keep".utf8).write(to: unrelated)
                try Data("stale".utf8).write(to: directory.url.appending(path: "gone.internal.zone"))

                try await self.withServer(fixture) { url, stopServer in
                    let exporter = DNSZoneExporter(
                        client: app.client, controlPlaneURL: url, token: Self.token, directory: directory,
                        logger: app.logger)
                    let running = Task { try await exporter.run() }
                    defer { running.cancel() }

                    try await self.eventually("the first export") {
                        contents("acme.internal")?.contains("web.acme.internal.") == true
                    }
                    #expect(contents("gone.internal") == nil)
                    #expect(FileManager.default.fileExists(atPath: unrelated.path))
                    let mode = try FileManager.default.attributesOfItem(
                        atPath: directory.url.appending(path: "acme.internal.zone").path)[.posixPermissions]
                    #expect((mode as? NSNumber)?.intValue == 0o644)

                    // An idle exporter has a request parked, so everything from
                    // here on reaches it through the doorbell.
                    try await self.eventually("the exporter to park") {
                        await !app.desiredStatePollRegistry.parkedAgentKeys.isEmpty
                    }
                    let created = try await app.client.post("\(url)/api/dns-zones/\(zone.requireID())/records") {
                        $0.headers.bearerAuthorization = .init(token: apiKey)
                        try $0.content.encode(CreateDNSRecordRequest(name: "www", type: .a, value: "10.0.0.1"))
                    }
                    #expect(created.status == .ok)
                    try await self.eventually("the new record") {
                        contents("acme.internal")?.contains("www.acme.internal.") == true
                    }

                    #expect(try await VM.reap(vm, on: app.db, app: app))
                    try await self.eventually("the deleted VM's names to go") {
                        contents("acme.internal")?.contains("web.") == false && contents("8.9.10.in-addr.arpa") == nil
                    }

                    let off = try await app.client.put("\(url)/api/dns-zones/\(zone.requireID())/inbound") {
                        $0.headers.bearerAuthorization = .init(token: apiKey)
                        try $0.content.encode(SetDNSZoneInboundRequest(enabled: false))
                    }
                    #expect(off.status == .ok)
                    try await self.eventually("the zone's file to go") { contents("acme.internal") == nil }

                    let on = try await app.client.put("\(url)/api/dns-zones/\(zone.requireID())/inbound") {
                        $0.headers.bearerAuthorization = .init(token: apiKey)
                        try $0.content.encode(SetDNSZoneInboundRequest(enabled: true))
                    }
                    #expect(on.status == .ok)
                    try await self.eventually("the zone's file to return") { contents("acme.internal") != nil }

                    await stopServer()
                    await #expect(throws: (any Error).self) { try await exporter.export(ifChangedFrom: nil) }
                    // An init container must not hold DNS back when there is
                    // already something to serve.
                    try await exporter.runOnce()
                    #expect(contents("acme.internal") != nil)
                }
            }
        }
    }

    @Test("After a database restore, the exporter gets serials above those it served")
    func exporterRecoversFromRestore() async throws {
        try await withFixture { fixture in
            let zone = try await fixture.zone("acme.internal")
            let before = try #require(try await fixture.export()["acme.internal"]?.serial)
            try await self.withDirectory { directory in
                try await self.withServer(fixture) { url, _ in
                    let exporter = DNSZoneExporter(
                        client: fixture.app.client, controlPlaneURL: url, token: Self.token,
                        directory: directory, logger: fixture.app.logger)
                    func file() throws -> String {
                        try String(
                            contentsOf: directory.url.appending(path: "acme.internal.zone"), encoding: .utf8)
                    }

                    let record = try await fixture.record("late", .a, "10.0.0.1", in: zone)
                    let sql = try #require(fixture.app.db as? any SQLDatabase)
                    try await sql.raw("UPDATE dns_zone_serials SET serial = serial + 1000").run()
                    let served = try await exporter.export(ifChangedFrom: nil)
                    let later = try #require(try await fixture.export()["acme.internal"]?.serial)
                    #expect(later > before + 1000)
                    #expect(try file().contains("(\(later) "))

                    // The backup has neither the record nor the later serial.
                    try await record.delete(on: fixture.app.db)
                    _ = try await fixture.export()
                    try await sql.raw("UPDATE dns_zone_serials SET serial = \(bind: Int64(before))").run()

                    let restored = try await exporter.export(ifChangedFrom: served)
                    let contents = try file()
                    #expect(contents.contains("(\(later + 1) "))
                    #expect(!contents.contains("late.acme.internal."))
                    // Nothing is ahead any more, so the serial stays.
                    fixture.app.desiredStatePollHoldWindow = .milliseconds(50)
                    #expect(try await exporter.export(ifChangedFrom: restored) == restored)
                }
            }
        }
    }

    @Test("A restored zone that arrives at a served serial with other contents gets a higher one")
    func exporterRecoversFromReusedSerial() async throws {
        try await withFixture { fixture in
            let zone = try await fixture.zone("acme.internal")
            try await self.withDirectory { directory in
                try await self.withServer(fixture) { url, _ in
                    let exporter = DNSZoneExporter(
                        client: fixture.app.client, controlPlaneURL: url, token: Self.token,
                        directory: directory, logger: fixture.app.logger)
                    let lost = try await fixture.record("lost", .a, "10.0.0.1", in: zone)
                    let served = try await exporter.export(ifChangedFrom: nil)
                    let serial = try #require(try await fixture.export()["acme.internal"]?.serial)

                    try await lost.delete(on: fixture.app.db)
                    try await fixture.record("kept", .a, "10.0.0.2", in: zone)
                    _ = try await fixture.export()
                    let sql = try #require(fixture.app.db as? any SQLDatabase)
                    try await sql.raw("UPDATE dns_zone_serials SET serial = \(bind: Int64(serial))").run()

                    #expect(try await exporter.export(ifChangedFrom: served) != served)
                    let contents = try String(
                        contentsOf: directory.url.appending(path: "acme.internal.zone"), encoding: .utf8)
                    #expect(contents.contains("kept"))
                    #expect(try #require(try await fixture.export()["acme.internal"]?.serial) > serial)
                }
            }
        }
    }

    @Test("A zone that is off loses its file even when another zone can't be written")
    func removesDespiteFailedWrite() async throws {
        try await withDirectory { directory in
            _ = try directory.replace(with: [.init(name: "off.internal", serial: 1, contents: "old")])
            // A directory where the temporary file goes makes the write fail.
            try FileManager.default.createDirectory(
                at: directory.url.appending(path: "new.internal.zone.new"), withIntermediateDirectories: false)
            #expect(throws: (any Error).self) {
                try directory.replace(with: [.init(name: "new.internal", serial: 1, contents: "new")])
            }
            let isEmpty = try directory.isEmpty
            #expect(isEmpty)
        }
    }

    @Test("A refused token leaves the files alone")
    func refusedTokenKeepsFiles() async throws {
        try await withFixture { fixture in
            try await self.withDirectory { directory in
                _ = try directory.replace(with: [.init(name: "acme.internal", serial: 1, contents: "kept")])
                try await self.withServer(fixture) { url, _ in
                    let exporter = DNSZoneExporter(
                        client: fixture.app.client, controlPlaneURL: url, token: "wrong", directory: directory,
                        logger: fixture.app.logger)
                    await #expect(throws: DNSZoneExporter.ExportError.self) {
                        try await exporter.export(ifChangedFrom: nil)
                    }
                    let isEmpty = try directory.isEmpty
                    #expect(!isEmpty)
                }
            }
        }
    }

    @Test("A zone name that is not a domain name never reaches the file system")
    func refusesUnsafeNames() async throws {
        try await withDirectory { directory in
            #expect(throws: DNSZoneExporter.ExportError.self) {
                try directory.replace(with: [.init(name: "../escape", serial: 1, contents: "")])
            }
            let isEmpty = try directory.isEmpty
            #expect(isEmpty)
        }
    }
}

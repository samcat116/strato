import AppTestSupport
import Fluent
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import App

/// Which zones clients outside the overlay may resolve (STR-426, ADR 0016).
@Suite("DNS zone inbound setting", .serialized, .postgresFixture)
struct DNSZoneInboundTests {
    private struct Fixture {
        let app: Application
        let project: Project
        let otherProject: Project
        let adminToken: String
        /// Administers `project` and everything in it, but not the platform.
        let ownerToken: String

        func zone(_ name: String, in project: Project? = nil) async throws -> DNSZone {
            let zone = DNSZone(name: name, projectID: try (project ?? self.project).requireID())
            try await zone.save(on: app.db)
            return zone
        }

        func send(
            _ method: HTTPMethod, _ path: String, token: String, body: some Content
        ) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            try await app.test(method, "/api/dns-zones/\(path)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(body)
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        func setInbound(
            _ enabled: Bool, zone: DNSZone, token: String? = nil
        ) async throws -> TestingHTTPResponse {
            try await send(
                .PUT, "\(zone.requireID())/inbound", token: token ?? adminToken,
                body: SetDNSZoneInboundRequest(enabled: enabled))
        }

        func isOn(_ zone: DNSZone) async throws -> Bool? {
            try await DNSZone.find(zone.requireID(), on: app.db)?.inboundEnabled
        }

        func auditCount(_ type: AuditEventType) async throws -> Int {
            try await AuditEvent.query(on: app.db).filter(\.$eventType == type.rawValue).count()
        }
    }

    private func withFixture(
        maxConnectionsPerEventLoop: Int = 2, _ test: (Fixture) async throws -> Void
    ) async throws {
        try await withTestApp(maxConnectionsPerEventLoop: maxConnectionsPerEventLoop) { app in
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "platform-admin", email: "platform@example.com", isSystemAdmin: true)
            let owner = try await builder.createUser(username: "project-owner", email: "owner@example.com")
            let organization = try await builder.createOrganization(name: "First")
            try await builder.addUserToOrganization(user: owner, organization: organization, role: "admin")
            let project = try await builder.createProject(
                name: "First project", description: "", organization: organization)
            let otherOrganization = try await builder.createOrganization(name: "Second")
            let otherProject = try await builder.createProject(
                name: "Second project", description: "", organization: otherOrganization)
            try await test(
                Fixture(
                    app: app, project: project, otherProject: otherProject,
                    adminToken: try await admin.generateAPIKey(on: app.db),
                    ownerToken: try await owner.generateAPIKey(on: app.db)))
        }
    }

    @Test("A system administrator turns a zone on and off, and each change is audited once")
    func togglesAndAudits() async throws {
        try await withFixture { fixture in
            let zone = try await fixture.zone("acme.internal")
            #expect(zone.inboundEnabled == false)

            for enabled in [true, true, false, false] {
                let response = try await fixture.setInbound(enabled, zone: zone)
                #expect(response.status == .ok)
                #expect(try response.content.decode(DNSZoneResponse.self).inboundEnabled == enabled)
                #expect(try await fixture.isOn(zone) == enabled)
            }
            #expect(try await fixture.auditCount(.dnsInboundEnabled) == 1)
            #expect(try await fixture.auditCount(.dnsInboundDisabled) == 1)
        }
    }

    @Test("An organization administrator who owns the zone can't change the setting")
    func ownerIsRefused() async throws {
        try await withFixture { fixture in
            let zone = try await fixture.zone("acme.internal")
            let renamed = try await fixture.send(
                .PUT, "\(zone.requireID())", token: fixture.ownerToken,
                body: UpdateDNSZoneRequest(description: "mine"))
            #expect(renamed.status == .ok, "the owner must otherwise control this zone")

            let response = try await fixture.setInbound(true, zone: zone, token: fixture.ownerToken)
            #expect(response.status == .forbidden)
            #expect(try await fixture.isOn(zone) == false)
        }
    }

    @Test(
        "A name another project answers for outside, or its parent or child, is refused",
        arguments: ["corp.example.com", "example.com", "eu.corp.example.com"])
    func overlappingNameIsRefused(name: String) async throws {
        try await withFixture { fixture in
            let taken = try await fixture.zone("corp.example.com", in: fixture.otherProject)
            let zone = try await fixture.zone(name)
            #expect(try await fixture.setInbound(true, zone: taken).status == .ok)

            let refused = try await fixture.setInbound(true, zone: zone)
            #expect(refused.status == .conflict)
            #expect(try await fixture.isOn(zone) == false)

            #expect(try await fixture.setInbound(false, zone: taken).status == .ok)
            #expect(try await fixture.setInbound(true, zone: zone).status == .ok)
        }
    }

    @Test("Similar names and a project's own nested zones don't conflict")
    func unrelatedNamesAreAllowed() async throws {
        try await withFixture { fixture in
            let zones = [
                try await fixture.zone("corp.example.com", in: fixture.otherProject),
                try await fixture.zone("mycorp.example.com"),
                try await fixture.zone("acme.internal"),
                try await fixture.zone("dev.acme.internal"),
            ]
            for zone in zones {
                #expect(try await fixture.setInbound(true, zone: zone).status == .ok)
            }
        }
    }

    @Test("Of two projects claiming one name at once, exactly one gets it")
    func concurrentClaims() async throws {
        try await withFixture { fixture in
            let first = try await fixture.zone("corp.example.com")
            let second = try await fixture.zone("eu.corp.example.com", in: fixture.otherProject)
            async let firstResponse = fixture.setInbound(true, zone: first)
            async let secondResponse = fixture.setInbound(true, zone: second)
            let statuses = try await [firstResponse.status, secondResponse.status]
            #expect(statuses.contains(.ok))
            #expect(statuses.contains(.conflict))
        }
    }

    @Test("A zone that is on can't be renamed until it is turned off")
    func renameIsRefusedWhileOn() async throws {
        try await withFixture { fixture in
            let zone = try await fixture.zone("acme.internal")
            let path = "\(try zone.requireID())"
            #expect(try await fixture.setInbound(true, zone: zone).status == .ok)

            let refused = try await fixture.send(
                .PUT, path, token: fixture.ownerToken, body: UpdateDNSZoneRequest(name: "corp.example.com"))
            #expect(refused.status == .conflict)
            #expect(try await DNSZone.find(zone.requireID(), on: fixture.app.db)?.name == "acme.internal")
            let described = try await fixture.send(
                .PUT, path, token: fixture.ownerToken,
                body: UpdateDNSZoneRequest(name: "acme.internal", description: "still editable"))
            #expect(described.status == .ok)

            #expect(try await fixture.setInbound(false, zone: zone).status == .ok)
            let renamed = try await fixture.send(
                .PUT, path, token: fixture.ownerToken, body: UpdateDNSZoneRequest(name: "corp.example.com"))
            #expect(renamed.status == .ok)
        }
    }

    @Test("A name too long for the exported file can't be turned on, and the longest allowed one is written")
    func longestName() async throws {
        func name(_ length: Int) -> String {
            let label = String(repeating: "a", count: 63) + "."
            return String(String(repeating: label, count: 4).prefix(length - 1)) + "z"
        }
        let longest = DNSZoneFileDirectory.longestZoneName
        try await withFixture { fixture in
            let tooLong = try await fixture.setInbound(true, zone: fixture.zone(name(longest + 1)))
            let allowed = try await fixture.setInbound(true, zone: fixture.zone(name(longest)))
            #expect([tooLong.status, allowed.status] == [.badRequest, .ok])
        }
        let url = FileManager.default.temporaryDirectory.appending(path: "dns-names-\(UUID())")
        defer { try? FileManager.default.removeItem(at: url) }
        let written = try DNSZoneFileDirectory(url: url)
            .replace(with: [.init(name: name(longest), serial: 1, contents: "zone")])
        #expect(written == [name(longest) + ".zone"])
    }

    @Test("Repeating a zone's old name doesn't undo a rename that is being committed")
    func staleNameIsNotWrittenBack() async throws {
        // The rename stays open while the request and the check for it run.
        try await withFixture(maxConnectionsPerEventLoop: 8) { fixture in
            let zone = try await fixture.zone("acme.internal")
            let zoneID = try zone.requireID()
            let sql = try #require(fixture.app.db as? any SQLDatabase)
            let request = try await fixture.app.db.transaction { db in
                try await (db as! any SQLDatabase).raw(
                    """
                    UPDATE dns_zones SET name = 'corp.example.com', inbound_enabled = true
                    WHERE id = \(bind: zoneID)
                    """
                ).run()
                // Until the commit the request reads the old name, and then
                // waits for the row.
                let request = Task {
                    try await fixture.send(
                        .PUT, "\(zoneID)", token: fixture.ownerToken,
                        body: UpdateDNSZoneRequest(name: "acme.internal", description: "edited"))
                }
                for _ in 0..<200 {
                    let waiting = try await sql.raw(
                        """
                        SELECT COUNT(*) AS count FROM pg_stat_activity
                        WHERE datname = current_database() AND wait_event_type = 'Lock'
                          AND query ILIKE '%dns_zones%'
                        """
                    ).first(decodingColumn: "count", as: Int.self)
                    if waiting ?? 0 > 0 { return request }
                    try await Task.sleep(for: .milliseconds(50))
                }
                Issue.record("The request never waited for the zone's row")
                return request
            }
            #expect(try await request.value.status == .ok)
            let stored = try #require(try await DNSZone.find(zoneID, on: fixture.app.db))
            #expect(stored.name == "corp.example.com")
            #expect(stored.zoneDescription == "edited")
        }
    }

    @Test("The warning names only registering networks without external access, and only while on")
    func warnsAboutUnreachableNetworks() async throws {
        try await withFixture { fixture in
            let zone = try await fixture.zone("acme.internal")
            let zoneID = try zone.requireID()
            let builder = TestDataBuilder(db: fixture.app.db)
            for (index, (name, externalAccess, primary)) in [
                ("open", true, true), ("isolated", false, true), ("isolated-guest", false, false),
            ].enumerated() {
                let network = try await builder.createNetwork(
                    name: name, project: fixture.project, subnet: "10.\(index).0.0/24",
                    gateway: "10.\(index).0.1", externalAccess: externalAccess)
                try await DNSZoneNetwork(zoneID: zoneID, logicalNetworkID: network.requireID())
                    .save(on: fixture.app.db)
                if primary {
                    network.$primaryDNSZone.id = zoneID
                    try await network.save(on: fixture.app.db)
                }
            }

            let on = try await fixture.setInbound(true, zone: zone).content.decode(DNSZoneResponse.self)
            let warning = try #require(on.inboundWarning)
            #expect(warning.contains("'isolated'"))
            #expect(!warning.contains("'open'"))
            #expect(!warning.contains("'isolated-guest'"))

            let off = try await fixture.setInbound(false, zone: zone).content.decode(DNSZoneResponse.self)
            #expect(off.inboundWarning == nil)
        }
    }
}

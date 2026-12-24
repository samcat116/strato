import Crypto
import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// The zone files outside clients are answered from (STR-427, ADR 0016): every
/// zone that is on for them, and the reverse zones of its addresses.
struct DNSZoneExport: Content, Equatable {
    struct Zone: Content, Equatable {
        /// Lowercased, without a trailing dot.
        let name: String
        let serial: UInt32
        /// A complete zone file.
        let contents: String
    }

    /// Ordered by name.
    let zones: [Zone]

    /// Covers the contents and not only the serials: after a database restore,
    /// a different change can arrive at a serial that was already served.
    var etag: String {
        let digest = SHA256.hash(data: Data(zones.map { "\($0.name)\n\($0.contents)" }.joined(separator: "\n").utf8))
        return "\"\(digest.map { String(format: "%02x", $0) }.joined())\""
    }

    /// `refresh` is short because it is what catches a change notice that a
    /// secondary missed. `minimum` is short because it is how long an outside
    /// resolver may go on denying a name it asked for just before the VM existed.
    static let soaTimers = DNSZoneFileRenderer.SOATimers(
        refresh: 300, retry: 60, expire: 604_800, minimum: 30)

    /// Render the zones as they are now, giving any whose contents changed a
    /// higher serial.
    ///
    /// The whole read runs under one deployment-wide lock. Replicas would
    /// otherwise race, and the one that read older rows could publish them under
    /// the newer serial.
    ///
    /// Unchanged zones get a new serial too when theirs is not above
    /// `serialsAbove`, which an exporter sends after a database restore. The
    /// stored serial and hash then both date from the backup, so they agree with
    /// each other, while CoreDNS and its secondaries hold a later serial and
    /// would ignore the restored one.
    static func current(
        on db: any Database, serialsAbove floor: UInt32? = nil, logger: Logger
    ) async throws -> Self {
        try await db.transaction { tx in
            guard let sql = tx as? any SQLDatabase else { preconditionFailure("SQL required") }
            try await AdvisoryLock.acquireTransactionLock(.singleton(.dnsExport), on: tx)

            let (zones, groupingDiagnostics) = DNSZoneFileRenderer.zones(from: try await desiredZones(on: tx))
            // Forget the contents of zones that are not served now. One that comes
            // back unchanged then gets a new serial too, because the stored one
            // can predate a restore and be below what a secondary still holds.
            try await sql.raw(
                """
                UPDATE dns_zone_serials SET content_hash = ''
                WHERE content_hash <> '' AND name <> ALL(\(bind: zones.map(\.origin)))
                """
            ).run()
            guard !zones.isEmpty else { return Self(zones: []) }
            let stored = try await sql.select().columns("name", "serial", "content_hash").from("dns_zone_serials")
                .where("name", .in, zones.map(\.origin))
                .all(decoding: StoredSerial.self)
            let storedByName = Dictionary(uniqueKeysWithValues: stored.map { ($0.name, $0) })

            var diagnostics = groupingDiagnostics
            var changed: [Logger.MetadataValue] = []
            var exported: [Zone] = []
            for zone in zones {
                // Serial 0 stands in while hashing, so the hash covers
                // everything about the file except the serial it decides.
                let unnumbered = DNSZoneFileRenderer.contents(of: zone, serial: 0, timers: soaTimers)
                let hash = SHA256.hash(data: Data(unnumbered.contents.utf8))
                    .map { String(format: "%02x", $0) }.joined()
                let serial: Int64
                if let current = storedByName[zone.origin], current.contentHash == hash,
                    current.serial > Int64(floor ?? 0)
                {
                    serial = current.serial
                } else {
                    serial = try await advanceSerial(
                        of: zone.origin, contentHash: hash, above: floor ?? 0, on: sql)
                    changed.append(.string(zone.origin))
                    diagnostics.append(contentsOf: unnumbered.diagnostics)
                }
                let number = UInt32(serial)
                exported.append(
                    Zone(
                        name: zone.origin, serial: number,
                        contents: DNSZoneFileRenderer.contents(of: zone, serial: number, timers: soaTimers)
                            .contents))
            }
            if !changed.isEmpty {
                logger.info("Exported DNS zones changed", metadata: ["zones": .array(changed)])
                for diagnostic in diagnostics {
                    logger.warning("Left a record out of the exported DNS zones: \(diagnostic)")
                }
            }
            return Self(zones: exported)
        }
    }

    private struct StoredSerial: Decodable {
        let name: String
        let serial: Int64
        let contentHash: String

        enum CodingKeys: String, CodingKey {
            case name, serial
            case contentHash = "content_hash"
        }
    }

    /// At least the current time, so a zone that changes after its database was
    /// restored from a backup does not resume below serials already served.
    ///
    /// A `floor` more than a day ahead of the clock counts as a day ahead: a
    /// wrong one must not use up the 32 bits a serial has.
    private static func advanceSerial(
        of name: String, contentHash: String, above floor: UInt32, on sql: any SQLDatabase
    ) async throws -> Int64 {
        let row = try await sql.raw(
            """
            INSERT INTO dns_zone_serials (name, serial, content_hash)
            SELECT \(bind: name), GREATEST(now, LEAST(\(bind: Int64(floor))::bigint, now + 86400) + 1), \(bind: contentHash)
            FROM (SELECT extract(epoch FROM clock_timestamp())::bigint AS now) AS clock
            ON CONFLICT (name) DO UPDATE SET
                serial = GREATEST(dns_zone_serials.serial + 1, EXCLUDED.serial),
                content_hash = EXCLUDED.content_hash
            RETURNING serial
            """
        ).first(decodingColumn: "serial", as: Int64.self)
        guard let row else { throw Abort(.internalServerError, reason: "DNS zone serial was not stored") }
        return row
    }

    /// The zones as a guest would see them: `desiredZone` leaves out records for
    /// the external view.
    private static func desiredZones(on db: any Database) async throws -> [DesiredDNSZone] {
        let zones = try await DNSZone.query(on: db).filter(\.$inboundEnabled == true).all()
        let names = Dictionary(uniqueKeysWithValues: try zones.map { (try $0.requireID(), $0.name) })
        return try await DNSZoneAssembler.assemble(zones: names, on: db)
            .map { DNSZoneAssembler.desiredZone($0, networkIDs: []) }
    }
}

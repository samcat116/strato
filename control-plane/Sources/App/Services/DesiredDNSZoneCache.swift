import Foundation
import StratoShared
import Vapor

/// The wire contents of DNS zones, built once per change and shared by all the
/// desired-state polls on this replica.
///
/// Never the source of truth: the caller reads the zone's current fingerprint
/// from PostgreSQL first, and only contents with that fingerprint are returned.
/// A stale entry can therefore not be served, and losing one costs one build.
actor DesiredDNSZoneCache {
    typealias Build = @Sendable () async throws -> (fingerprint: String, zone: DesiredDNSZone)?

    private struct Entry {
        let fingerprint: String
        let zone: DesiredDNSZone
        var lastUsed: ContinuousClock.Instant
    }

    /// A zone that nobody has asked for in this long is dropped: it was deleted
    /// or detached, or its hosts poll another replica now.
    private static let idleLifetime: Duration = .seconds(600)

    private var entries: [UUID: Entry] = [:]
    private var builds: [UUID: (id: UUID, fingerprint: String, task: Task<DesiredDNSZone?, any Error>)] = [:]

    /// How many zones were built. Test seam.
    private(set) var buildCount = 0

    /// The zone's contents, without `networkIds`, or nil if it is gone.
    ///
    /// A change wakes every host of the zone at once, so polls that need the
    /// same contents wait for one build. `build` may return newer contents than
    /// `fingerprint`, with the fingerprint that belongs to them.
    func zone(_ zoneID: UUID, fingerprint: String, build: @escaping Build) async throws -> DesiredDNSZone? {
        if let entry = entries[zoneID], entry.fingerprint == fingerprint {
            entries[zoneID]?.lastUsed = .now
            return entry.zone
        }
        if let running = builds[zoneID], running.fingerprint == fingerprint {
            return try await running.task.value
        }

        // Not a child of this request: others may wait for it when this one's
        // client hangs up. This request still waits for its end, so the build
        // doesn't outlive the requests that need the database.
        let id = UUID()
        let task = Task {
            let built = try await build()
            self.store(built, for: zoneID)
            return built?.zone
        }
        builds[zoneID] = (id, fingerprint, task)
        buildCount += 1
        defer { if builds[zoneID]?.id == id { builds[zoneID] = nil } }
        return try await task.value
    }

    private func store(_ built: (fingerprint: String, zone: DesiredDNSZone)?, for zoneID: UUID) {
        let now = ContinuousClock.now
        entries[zoneID] = built.map { Entry(fingerprint: $0.fingerprint, zone: $0.zone, lastUsed: now) }
        entries = entries.filter { now - $0.value.lastUsed < Self.idleLifetime }
    }
}

extension Application {
    private struct DesiredDNSZoneCacheKey: StorageKey, LockKey {
        typealias Value = DesiredDNSZoneCache
    }

    var desiredDNSZoneCache: DesiredDNSZoneCache {
        lazyService(DesiredDNSZoneCacheKey.self) { DesiredDNSZoneCache() }
    }
}

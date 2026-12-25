import Foundation
import StratoShared

/// How OSDs and hosts leave a cluster, and how it changes its version (STR-159).
extension CephClusterConfigurator {
    // MARK: OSDs

    /// Takes away the OSDs and hosts that are to go, each as far as it can be done
    /// now. Returns whether anything changed.
    func removeWhatIsToGo(_ settings: CephClusterSettings, _ outcome: inout Outcome) async -> Bool {
        var changed = false
        let leaving = Set(desired.departures.values.map(\.hostname))
        let removals = desired.osdRemovals.values
        let look = outcome.look

        for osd in look.osds
        where settings.work.removalQueue[osd.id] != nil && !leaving.contains(osd.hostname)
            && !removals.contains(where: { $0.osdID == osd.id })
        {
            await attempt("osd.\(osd.id) couldn't be kept", &outcome) { outcome in
                try await ceph("orch", "osd", "rm", "stop", "\(osd.id)")
                outcome.work?.removalQueue[osd.id] = nil
                changed = true
            }
        }
        for removal in removals {
            guard let osd = look.osds.first(where: { $0.id == removal.osdID }) else { continue }
            await attempt("osd.\(osd.id) couldn't be removed", &outcome) { outcome in
                if try await remove(osd, keepsID: removal.keepsID, settings.work, &outcome) { changed = true }
            }
        }
        for departure in desired.departures.values {
            guard let host = look.hosts.first(where: { $0.hostname == departure.hostname }) else { continue }
            await attempt("\(host.hostname) couldn't leave", &outcome) { outcome in
                if departure.isLost {
                    if try await writeOff(host, settings, &outcome) { changed = true }
                } else if try await drain(host, settings, &outcome) {
                    changed = true
                }
            }
        }
        return changed
    }

    /// Returns whether anything changed.
    private func remove(
        _ osd: ObservedCephOsd, keepsID: Bool, _ work: CephClusterWork, _ outcome: inout Outcome
    ) async throws -> Bool {
        let name = "osd.\(osd.id)"
        let isKnown = work.daemons.contains { $0.name == name }
        if osd.isDestroyed {
            guard !keepsID else { return false }
            try await ceph("osd", "purge", "\(osd.id)", "--yes-i-really-mean-it")
            return true
        }
        if osd.isUp {
            outcome.waits.append("moving data off \(name)")
            guard work.removalQueue[osd.id] == nil else { return false }
            // Ceph answers that it did nothing as if that were fine.
            guard isKnown else {
                throw CephClusterError.commandFailed("Ceph's orchestrator doesn't know its daemon")
            }
            try await ceph(["orch", "osd", "rm", "\(osd.id)", "--zap"] + (keepsID ? ["--replace"] : []))
            logger.notice("Ceph moves the data of a disk away", metadata: ["osd": "\(name)"])
            return true
        }

        // The orchestrator itself stopped it, and is about to remove and erase it.
        if work.removalQueue[osd.id]?.isEmptied == true {
            outcome.waits.append("erasing the disk of \(name)")
            return false
        }

        // The orchestrator would wait until every copy is back, and with three
        // hosts there is no place for them without this very disk.
        guard outcome.look.isDataAvailable else {
            outcome.waits.append("waiting until all data is available without \(name)")
            return false
        }
        if work.removalQueue[osd.id] != nil { try await ceph("orch", "osd", "rm", "stop", "\(osd.id)") }
        if isKnown { try await ceph("orch", "daemon", "rm", name, "--force") }
        try await ceph("osd", keepsID ? "destroy" : "purge", "\(osd.id)", "--yes-i-really-mean-it")
        logger.notice("Wrote off a disk of the Ceph cluster that was down", metadata: ["osd": "\(name)"])
        return true
    }

    /// Ceph warns about a crash for two weeks. A disk that is pulled or dies makes
    /// its daemon crash, so without this a cluster would stay unhealthy long after
    /// the disk was replaced. Crashes of daemons that are still the same stay.
    func forgetSettledCrashes(_ work: CephClusterWork, _ outcome: inout Outcome) async {
        let settled = work.crashes.filter { crash in
            guard crash.mgr_module == nil, let name = crash.entity_name else { return false }
            if let daemon = work.daemons.first(where: { $0.name == name }) {
                // Both are in UTC and the same ISO 8601 format.
                return name.hasPrefix("osd.") && daemon.created.map { $0 > crash.timestamp } == true
            }
            return ["osd.", "mon.", "mgr."].contains { name.hasPrefix($0) }
        }
        for crash in settled {
            await attempt("A crash that is over couldn't be archived", &outcome) { _ in
                try await ceph("crash", "archive", crash.crash_id)
            }
        }
    }

    // MARK: Hosts

    /// Returns whether anything changed.
    private func drain(
        _ host: CephClusterLook.Host, _ settings: CephClusterSettings, _ outcome: inout Outcome
    ) async throws -> Bool {
        let name = host.hostname
        let disks = CephServiceSpec.disksName(on: name)
        guard host.isLeaving else {
            outcome.waits.append("moving data off \(name)")
            // Otherwise Ceph takes the emptied disks again.
            if let service = settings.services[disks], service.unmanaged != true {
                try await ceph("orch", "set-unmanaged", disks)
            }
            // It refuses while a service names the host, which only that one does.
            try await ceph("orch", "host", "drain", name, "--force", "--zap-osd-devices")
            logger.notice("A host starts to leave the site's Ceph cluster", metadata: ["host": "\(name)"])
            return true
        }
        let osds = outcome.look.osds.filter { $0.optionalHostname == name }
        guard osds.isEmpty else {
            var changed = false
            for osd in osds {
                if try await remove(osd, keepsID: false, settings.work, &outcome) { changed = true }
            }
            return changed
        }
        guard !settings.work.daemons.contains(where: { $0.hostname == name }) else {
            outcome.waits.append("stopping Ceph's daemons on \(name)")
            return false
        }
        if settings.services[disks] != nil { try await ceph("orch", "rm", disks, "--force") }
        try await ceph("orch", "host", "rm", name, "--rm-crush-entry")
        logger.notice("A host left the site's Ceph cluster", metadata: ["host": "\(name)"])
        return true
    }

    /// Removes a host that won't come back. Returns whether anything changed.
    private func writeOff(
        _ host: CephClusterLook.Host, _ settings: CephClusterSettings, _ outcome: inout Outcome
    ) async throws -> Bool {
        let name = host.hostname
        guard host.isOffline else {
            outcome.waits.append("waiting until Ceph sees that \(name) is offline")
            return false
        }
        guard outcome.look.isDataAvailable else {
            outcome.waits.append("waiting until all data is available without \(name)")
            return false
        }
        let disks = CephServiceSpec.disksName(on: name)
        if settings.services[disks] != nil { try await ceph("orch", "rm", disks, "--force") }
        try await ceph("orch", "host", "rm", name, "--offline", "--force")
        logger.notice("Wrote off a host of the site's Ceph cluster", metadata: ["host": "\(name)"])
        return true
    }

    // MARK: Version

    /// Starts, follows or calls off a change of Ceph's version. Ceph replaces its
    /// daemons one after the other, and stops at the first that fails.
    func upgrade(_ work: CephClusterWork, _ outcome: inout Outcome) async {
        await attempt("Ceph's upgrade", &outcome) { outcome in
            guard let wanted = desired.optionalUpgrade else {
                guard work.startedUpgrade != nil else { return }
                if work.upgrade != nil { try await ceph("orch", "upgrade", "stop") }
                try await ceph("config-key", "rm", CephClusterWork.upgradeKey)
                return
            }
            let mark = "\(wanted.attempt) \(wanted.image)"
            var isDone = false
            if work.startedUpgrade == mark, work.upgrade == nil, work.versions.count == 1 {
                isDone = try await isEveryDaemon(on: wanted.image)
            }
            // Neither running nor done: somebody stopped it, or it never started.
            guard work.startedUpgrade == mark, work.upgrade != nil || isDone else {
                // A host that was away stops an upgrade, and the orchestrator may
                // go on calling it offline long after it is back, and refuse. A
                // new manager looks again. Once per attempt, as it may be right.
                let freshManager = "\(wanted.attempt)+mgr \(wanted.image)"
                if ![mark, freshManager].contains(work.startedUpgrade), outcome.look.hosts.contains(where: \.isOffline)
                {
                    try await ceph("config-key", "set", CephClusterWork.upgradeKey, freshManager)
                    try await ceph("mgr", "fail")
                    outcome.look.hasManager = false
                    return
                }
                let isStopped = work.upgrade != nil && work.startedUpgrade?.hasSuffix(" " + wanted.image) == true
                if work.upgrade != nil, !isStopped { try await ceph("orch", "upgrade", "stop") }
                // First, because only an upgrade that has this mark can be stopped.
                try await ceph("config-key", "set", CephClusterWork.upgradeKey, mark)
                // To start one that stopped at an error lets it go on too, but only
                // when the orchestrator next wakes up, up to ten minutes later.
                try await ceph(["orch", "upgrade"] + (isStopped ? ["resume"] : ["start", "--image", wanted.image]))
                logger.notice("Ceph's daemons move to another image", metadata: ["image": "\(wanted.image)"])
                outcome.upgrade = ObservedCephUpgrade(attempt: wanted.attempt, isDone: false)
                outcome.waits.append("upgrading Ceph")
                return
            }
            var report = ObservedCephUpgrade(attempt: wanted.attempt, isDone: isDone)
            if let current = work.upgrade {
                report.optionalProgress = current.progress.flatMap { $0.isEmpty ? nil : $0 }
                let message = current.message.flatMap { $0.isEmpty ? nil : $0 }
                if current.is_paused == true {
                    report.error = message ?? "The upgrade is paused"
                    outcome.problems.append("Ceph's upgrade stopped. \(report.error)")
                } else {
                    report.optionalMessage = message
                    outcome.waits.append("upgrading Ceph")
                }
            }
            outcome.upgrade = report
        }
    }

    /// Asks Ceph, because its daemons name their image by digest.
    private func isEveryDaemon(on image: String) async throws -> Bool {
        let output = try await host.read([["ceph", "orch", "upgrade", "check", "--image", image]], fsid: fsid)
        return try CephOutput.outdatedDaemons(output[0]).isEmpty
    }

    // MARK: Helpers

    private func ceph(_ arguments: String...) async throws { try await ceph(arguments) }

    private func ceph(_ arguments: [String]) async throws {
        try await host.change(["ceph"] + arguments, input: nil, fsid: fsid)
    }

    /// Notes what goes wrong in `work`, so that the rest still gets its turn.
    private func attempt(
        _ failure: String, _ outcome: inout Outcome, _ work: (inout Outcome) async throws -> Void
    ) async {
        do { try await work(&outcome) } catch { outcome.problems.append("\(failure): \(Self.describe(error))") }
    }
}

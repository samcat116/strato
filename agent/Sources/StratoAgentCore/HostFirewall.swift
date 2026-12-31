import Foundation
import Logging

/// An nftables table of the agent's, with rules that keep VMs away from this
/// host's own services.
///
/// It is a table of its own, so that Docker's, firewalld's and an operator's
/// rules stay as they are. A packet has to pass every table: these rules can only
/// take away what the others allow, and nothing there can undo a drop here.
public struct HostFirewallTable: Sendable, Equatable {
    public let name: String
    /// Where the rules are saved.
    let scriptPath: String
    /// The systemd unit that loads them when the host starts.
    let unit: String

    private init(_ purpose: String) {
        name = "strato_\(purpose)"
        scriptPath = "/var/lib/strato/\(purpose)-firewall.nft"
        unit = "strato-\(purpose)-firewall.service"
    }

    public static let nat64 = Self("nat64")
    /// See `UplinkFirewallRules`.
    public static let uplink = Self("uplink")
    /// See `ResolverFirewallRules`.
    public static let resolver = Self("resolver")
}

public enum HostFirewallError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case unavailable(String)
    case commandFailed(String)
    /// The rules loaded, and were gone or different right after.
    case notKept

    public var description: String {
        switch self {
        case .unavailable(let reason): reason
        case .commandFailed(let output): "Could not set the firewall rules that keep VMs away from this host: \(output)"
        case .notKept: "Something removes the firewall rules that keep VMs away from this host as soon as they are set"
        }
    }
    public var errorDescription: String? { description }
}

/// The host's packet filter, as `HostFirewall` uses it.
public protocol HostFirewallHosting: Sendable {
    /// The rules on disk, which the host loads when it starts. Nil without any.
    func savedScript() async throws -> String?
    /// Also makes sure that the host loads them when it starts.
    func save(_ script: String) async throws
    func removeSaved() async throws
    /// Loads the rules on disk.
    func load() async throws
    func unload() async throws
    /// The rules in the kernel, as `nft` prints them. Nil when there are none.
    func listing() async throws -> String?
    /// An element after each change that anyone makes to the packet filter.
    func changes() async throws -> AsyncStream<Void>
    /// Withdraw dependent services while their protection is unavailable.
    func protectionFailed() async throws
    /// Bring back what `protectionFailed` withdrew.
    func protectionRestored() async throws
}

/// Keeps the rules of a `HostFirewallTable` loaded (STR-444).
///
/// Reloading a host's firewall often clears every table, so this doesn't wait for
/// the next sync: it puts the rules back as soon as the kernel reports a change.
/// The saved copy covers the time between the host's start and the agent's.
public actor HostFirewall {
    private let host: any HostFirewallHosting
    private let retryDelay: Duration
    private let settleDelay: Duration
    private let logger: Logger
    private var script: String?
    /// How `nft` printed `script` right after it was loaded.
    private var listing: String?
    private var watcher: Task<Void, Never>?
    private var tail: Task<Void, Never>?
    private var isWithdrawn = false

    public init(
        host: any HostFirewallHosting, retryDelay: Duration = .seconds(5),
        settleDelay: Duration = .milliseconds(200), logger: Logger
    ) {
        self.host = host
        self.retryDelay = retryDelay
        self.settleDelay = settleDelay
        self.logger = logger
    }

    /// A failed restore must not trigger a health check restart of a dependent service.
    /// Waits for a restore that is under way, which says nothing yet.
    public func isProtected() async -> Bool {
        await tail?.value
        return watcher != nil && listing != nil
    }

    /// Takes over the rules of an earlier agent process, without waiting for the
    /// control plane to answer.
    public func resume() async {
        do {
            try await inOrder { firewall in
                guard firewall.script == nil, let saved = try await firewall.host.savedScript() else { return }
                try await firewall.apply(saved)
            }
        } catch {
            logger.error("Could not restore the firewall rules: \(error)")
        }
    }

    /// Called on every sync, before the host opens what the rules protect. `script`
    /// is input for `nft -f`.
    public func install(_ script: String) async throws {
        try await inOrder { firewall in try await firewall.apply(script) }
    }

    /// For a caller that can't tell which rules are wanted now: keeps the ones that
    /// there are, and loads `fallback` when there are none.
    public func keep(orInstall fallback: String) async throws {
        try await inOrder { firewall in
            let saved = try await firewall.host.savedScript()
            try await firewall.apply(firewall.script ?? saved ?? fallback)
        }
    }

    /// Called once nothing needs the rules any more.
    public func remove() async throws {
        try await inOrder { firewall in
            guard try await firewall.host.savedScript() != nil || firewall.script != nil else { return }
            firewall.watcher?.cancel()
            firewall.watcher = nil
            firewall.script = nil
            firewall.listing = nil
            try await firewall.host.unload()
            // Last, because it is what tells a later process to clean up.
            try await firewall.host.removeSaved()
            firewall.logger.info("Removed the firewall rules")
        }
    }

    private func apply(_ new: String) async throws {
        // Before the check, or a change right after it would go unnoticed.
        if watcher == nil {
            let changes = try await host.changes()
            watcher = Task { [weak self] in
                for await _ in changes { await self?.restore() }
                await self?.watchEnded()
            }
        }
        try await host.save(new)
        if new == script, let listing, try await host.listing() == listing { return }
        let isChange = new != script
        // Set first, so that the watcher keeps trying when this fails.
        script = new
        listing = nil
        // A restart of nftables clears the tables twice, so rules that are loaded
        // in between are gone right away.
        for attempt in 0..<4 where listing == nil {
            if attempt > 0 { try await Task.sleep(for: settleDelay) }
            try await host.load()
            listing = try await host.listing()
        }
        guard listing != nil else { throw HostFirewallError.notKept }
        if isChange { logger.info("Loaded the firewall rules") }
        guard isWithdrawn else { return }
        do {
            try await host.protectionRestored()
            isWithdrawn = false
        } catch {
            logger.error("Cannot start the service again that needs the firewall: \(error)")
        }
    }

    private func watchEnded() async {
        guard !Task.isCancelled else { return }
        logger.warning("Lost track of changes to the host's firewall. The next sync starts watching again")
        watcher = nil
        await withdraw()
    }

    private func withdraw() async {
        listing = nil
        isWithdrawn = true
        do { try await host.protectionFailed() } catch {
            logger.error("Cannot stop the service after losing its firewall: \(error)")
        }
    }

    private func restore() async {
        var isRetry = false
        while !Task.isCancelled {
            do {
                try await inOrder { [isRetry] firewall in
                    try await firewall.restoreOnce(isRetry: isRetry)
                }
                // Another tool's reload is many changes in a row.
                try? await Task.sleep(for: settleDelay)
                return
            } catch {
                if !isRetry { logger.error("VMs may be able to reach this host's services: \(error)") }
                isRetry = true
                try? await Task.sleep(for: retryDelay)
            }
        }
    }

    private func restoreOnce(isRetry: Bool) async throws {
        guard let script else { return }
        if let listing, try await host.listing() == listing { return }
        if !isRetry { logger.warning("Something changed the firewall rules. Putting them back") }
        listing = nil
        try await apply(script)
    }

    /// Runs one operation at a time. An actor alone would let a restore start
    /// between the steps of an install.
    private func inOrder(
        _ operation: @escaping @Sendable (isolated HostFirewall) async throws -> Void
    ) async throws {
        let previous = tail
        let task = Task {
            await previous?.value
            do { try await operation(self) } catch {
                await withdraw()
                throw error
            }
        }
        tail = Task { _ = await task.result }
        try await task.value
    }
}

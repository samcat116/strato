import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Host firewall")
struct HostFirewallTests {
    private func firewall(_ host: FakeHost) -> HostFirewall {
        HostFirewall(
            host: host, retryDelay: .milliseconds(5), settleDelay: .zero, logger: Logger(label: "test"))
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<12_000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    @Test("Rules are saved before they are loaded, and left alone after that")
    func install() async throws {
        let host = FakeHost()
        let firewall = firewall(host)
        let rules = try UplinkFirewallRulesTests.rules()
        for _ in 0..<3 { try await firewall.install(rules.script) }
        #expect(await host.saved == rules.script)
        #expect(await host.loaded == rules.script)
        #expect(await host.loads == 1)
    }

    @Test("Changed settings replace the rules")
    func change() async throws {
        let host = FakeHost()
        let firewall = firewall(host)
        try await firewall.install(try UplinkFirewallRulesTests.rules().script)
        let rules = try UplinkFirewallRulesTests.rules(links: ["eth9"])
        try await firewall.install(rules.script)
        #expect(await host.loaded == rules.script)
        #expect(await host.saved == rules.script)
    }

    @Test("Rules that someone removes or edits come back without a sync", arguments: [nil, "table inet other"])
    func restore(replacement: String?) async throws {
        let host = FakeHost()
        let firewall = firewall(host)
        let rules = try UplinkFirewallRulesTests.rules()
        try await firewall.install(rules.script)
        await host.tamper(replacement)
        #expect(await eventually { await host.loaded == rules.script })
    }

    @Test("A restore that fails is tried again")
    func restoreRetry() async throws {
        let host = FakeHost()
        let firewall = firewall(host)
        let rules = try UplinkFirewallRulesTests.rules()
        try await firewall.install(rules.script)
        await host.failLoads(3)
        await host.tamper(nil)
        #expect(await eventually { await host.loaded == rules.script })
        #expect(await host.loads == 5)
        #expect(await host.withdrawals == 3)
        #expect(await firewall.isProtected())
        #expect(await host.restorations == 1)
    }

    @Test("Rules that another reload clears right away are loaded again, and nothing is withdrawn")
    func clearedTwice() async throws {
        let host = FakeHost()
        let firewall = firewall(host)
        try await firewall.install("rules")
        await host.clearAfterLoads(2)
        await host.tamper(nil)
        #expect(await eventually { await host.loads == 4 })
        #expect(await firewall.isProtected())
        #expect(await host.loaded == "rules")
        #expect(await host.withdrawals == 0)
        #expect(await host.restorations == 0)
    }

    @Test("Rules that never stay withdraw the service")
    func neverKept() async throws {
        let host = FakeHost()
        await host.clearAfterLoads(.max)
        let firewall = firewall(host)
        await #expect(throws: HostFirewallError.notKept) { try await firewall.install("rules") }
        #expect(await host.withdrawals >= 1)
        #expect(await host.restorations == 0)
    }

    @Test("When the rules don't load, the caller hears about it")
    func failure() async throws {
        let host = FakeHost()
        await host.failLoads(1)
        let firewall = firewall(host)
        await #expect(throws: HostFirewallError.self) {
            try await firewall.install(try UplinkFirewallRulesTests.rules().script)
        }
        try await firewall.install(try UplinkFirewallRulesTests.rules().script)
        #expect(await host.loaded != nil)
    }

    @Test("A restarted agent guards the saved rules before the first sync")
    func resume() async throws {
        let host = FakeHost(saved: "rules")
        let firewall = firewall(host)
        await firewall.resume()
        #expect(await host.loaded == "rules")
        await host.tamper(nil)
        #expect(await eventually { await host.loaded == "rules" })
    }

    @Test("Without a routed uplink nothing is loaded, and leftovers are removed")
    func remove() async throws {
        let untouched = FakeHost()
        let idle = firewall(untouched)
        await idle.resume()
        try await idle.remove()
        #expect(await untouched.loads == 0)
        #expect(await untouched.unloads == 0)

        let host = FakeHost(saved: "rules")
        let firewall = firewall(host)
        await firewall.resume()
        try await firewall.remove()
        #expect(await host.loaded == nil)
        #expect(await host.saved == nil)
        await host.tamper("someone else's")
        try await Task.sleep(for: .milliseconds(30))
        #expect(await host.loads == 1)
    }

    @Test("Without knowing the rules wanted now, the agent keeps the ones there are")
    func keep() async throws {
        let fresh = FakeHost()
        let firewall = HostFirewall(host: fresh, logger: Logger(label: "test"))
        try await firewall.keep(orInstall: "fallback")
        #expect(await fresh.loaded == "fallback")
        try await firewall.install("wanted")
        try await firewall.keep(orInstall: "fallback")
        #expect(await fresh.loaded == "wanted")

        let restarted = FakeHost(saved: "saved")
        try await HostFirewall(host: restarted, logger: Logger(label: "test")).keep(orInstall: "fallback")
        #expect(await restarted.loaded == "saved")
    }

    @Test("The host loads the rules when it starts, and again after nftables does")
    func unit() {
        let unit = HostFirewallHost.unitFile(nft: "/usr/sbin/nft", scriptPath: "/var/lib/strato/rules.nft")
        for line in [
            "Before=network-pre.target shutdown.target", "After=nftables.service", "PartOf=nftables.service",
            "ReloadPropagatedFrom=nftables.service", "ExecStart=/usr/sbin/nft -f /var/lib/strato/rules.nft",
            "ExecReload=/usr/sbin/nft -f /var/lib/strato/rules.nft", "WantedBy=sysinit.target",
        ] { #expect(unit.contains("\n\(line)\n")) }
    }
}

private actor FakeHost: HostFirewallHosting {
    private(set) var saved: String?
    private(set) var loaded: String?
    private(set) var loads = 0
    private(set) var unloads = 0
    private var failures = 0
    private(set) var withdrawals = 0

    private var clears = 0
    private(set) var restorations = 0

    func protectionFailed() { withdrawals += 1 }
    func protectionRestored() { restorations += 1 }
    func clearAfterLoads(_ count: Int) { clears = count }
    private var watchers: [AsyncStream<Void>.Continuation] = []

    init(saved: String? = nil) { self.saved = saved }

    func failLoads(_ count: Int) { failures = count }

    func tamper(_ rules: String?) {
        loaded = rules
        notify()
    }

    func savedScript() -> String? { saved }
    func save(_ script: String) { saved = script }
    func removeSaved() { saved = nil }

    func load() throws {
        loads += 1
        if failures > 0 {
            failures -= 1
            throw HostFirewallError.commandFailed("no")
        }
        loaded = saved
        if clears > 0 {
            clears -= 1
            loaded = nil
        }
        notify()
    }

    func unload() {
        unloads += 1
        loaded = nil
        notify()
    }

    func listing() -> String? { loaded }

    func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        watchers.append(continuation)
        return stream
    }

    private func notify() {
        for watcher in watchers { watcher.yield() }
    }
}

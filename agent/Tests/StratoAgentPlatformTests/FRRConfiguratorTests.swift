import Logging
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentCore

@Suite("FRR configurator")
struct FRRConfiguratorTests {
    private func config(asNumber: UInt32 = 64512) throws -> FRRConfig {
        try #require(
            try FRRConfig(
                site: DesiredSiteUplink(
                    type: .bgp, gatewayCIDR: "203.0.113.1/24", asNumber: asNumber, addressPools: ["203.0.113.0/24"],
                    gatewayHosts: []),
                host: HostUplinkConfig(
                    loopback: IPv4Address("10.255.0.1"), links: [UplinkLink(interface: "eth0")])))
    }

    private func configurator(_ host: FakeFRR, clock: FakeInstant = FakeInstant()) -> FRRConfigurator {
        FRRConfigurator(host: host, now: { clock.now }, logger: Logger(label: "test"))
    }

    @Test("A new config is loaded, then saved, and left alone after that")
    func convergence() async throws {
        let host = FakeFRR(saved: "log syslog informational\n")
        let configurator = configurator(host)
        let text = try FRRConfigRenderer.render(config(), version: FRRVersion(major: 10, minor: 5))
        for _ in 0..<3 { await configurator.reconcile(try config()) }
        #expect(await host.events == [.load(text), .save(text)])
        #expect(await host.routesAreProtected)
        #expect(await configurator.status == .configured)
    }

    @Test("A restarted agent loads its config again but doesn't rewrite the file")
    func restart() async throws {
        let text = try FRRConfigRenderer.render(config(), version: FRRVersion(major: 10, minor: 5))
        let host = FakeFRR(saved: text)
        await configurator(host).reconcile(try config())
        #expect(await host.events == [.load(text)])
    }

    @Test("A changed file is put back")
    func changedFile() async throws {
        let host = FakeFRR(saved: nil)
        let configurator = configurator(host)
        await configurator.reconcile(try config())
        let text = try #require(await host.saved)
        await host.set(saved: text + "\nrouter ospf\n")
        await configurator.reconcile(try config())
        #expect(await host.saved == text)
    }

    @Test("When a config fails to load, the last working one comes back and stays on disk")
    func fallback() async throws {
        let clock = FakeInstant()
        let host = FakeFRR(saved: nil)
        let configurator = configurator(host, clock: clock)
        await configurator.reconcile(try config())
        let working = try #require(await host.saved)

        await host.failLoads(containing: "router bgp 64999", with: .loadFailed("no"))
        await configurator.reconcile(try config(asNumber: 64999))
        #expect(await host.saved == working)
        #expect(await host.events.last == .load(working))
        #expect(await configurator.status == .failed(FRRError.loadFailed("no").description))

        // Not again on every sync, but not never either.
        let attempts = await host.events.count
        await configurator.reconcile(try config(asNumber: 64999))
        #expect(await host.events.count == attempts)
        clock.advance(by: FRRConfigurator.retryDelay)
        await host.failLoads(containing: nil, with: .loadFailed("no"))
        await configurator.reconcile(try config(asNumber: 64999))
        #expect(await host.saved?.contains("router bgp 64999") == true)
        #expect(await configurator.status == .configured)
    }

    @Test("When the first config fails, the package's file stays and the host keeps its loopback")
    func firstLoadFails() async throws {
        let package = "log syslog informational\n"
        let host = FakeFRR(saved: package)
        await host.failLoads(containing: "router bgp", with: .loadFailed("no"))
        await configurator(host).reconcile(try config())
        #expect(await host.saved == package)
        #expect(await host.events.last == .load(package + "\ninterface lo\n ip address 10.255.0.1/32\nexit\n"))
    }

    @Test("Going back to the working settings doesn't wait for the retry")
    func revert() async throws {
        let host = FakeFRR(saved: nil)
        let configurator = configurator(host)
        await configurator.reconcile(try config())
        await host.failLoads(containing: "router bgp 64999", with: .loadFailed("no"))
        await configurator.reconcile(try config(asNumber: 64999))
        await configurator.reconcile(try config())
        #expect(await configurator.status == .configured)
    }

    @Test("A config FRR can't parse changes nothing, so nothing is put back")
    func refused() async throws {
        let host = FakeFRR(saved: nil)
        await host.failLoads(containing: "router bgp", with: .refused("line 3"))
        await configurator(host).reconcile(try config())
        #expect(await host.events.count == 1)
        #expect(await host.saved == nil)
    }

    @Test("A config that can't be saved is tried again on the next sync")
    func failedSave() async throws {
        let host = FakeFRR(saved: nil)
        let configurator = configurator(host)
        await host.failSaves(true)
        await configurator.reconcile(try config())
        #expect(await configurator.status != .configured)
        await host.failSaves(false)
        await configurator.reconcile(try config())
        #expect(await configurator.status == .configured)
        #expect(await host.saved != nil)
    }

    @Test("An operator's config is left alone")
    func operatorConfig() async throws {
        let host = FakeFRR(saved: "router bgp 65000\n neighbor 192.0.2.1 remote-as 65001\n")
        let configurator = configurator(host)
        await configurator.reconcile(try config())
        #expect(await host.events.isEmpty)
        #expect(await !host.routesAreProtected)
        #expect(await configurator.status == .failed(FRRError.operatorConfig.description))
    }

    @Test(
        "Nothing is loaded when FRR can't take the config",
        arguments: [
            FakeFRR(saved: nil, missingTool: "FRR isn't installed on this host"),
            FakeFRR(saved: nil, daemons: ["zebra", "staticd"]),
            FakeFRR(saved: nil, version: "8.4.4"),
        ])
    func unusable(host: FakeFRR) async throws {
        let configurator = configurator(host)
        await configurator.reconcile(try config())
        #expect(await host.events.isEmpty)
        guard case .failed = await configurator.status else {
            Issue.record("the problem must be reported")
            return
        }
    }

    @Test("Without a config FRR keeps what it has")
    func noConfig() async throws {
        let host = FakeFRR(saved: nil)
        let configurator = configurator(host)
        await configurator.reconcile(try config())
        let events = await host.events
        await configurator.reconcile(nil)
        await configurator.reject(.missingASNumber)
        #expect(await host.events == events)
        #expect(await configurator.status == .failed(FRRConfigError.missingASNumber.description))
    }
}

private final class FakeInstant: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(by duration: Duration) { instant.withLock { $0 += duration } }
}

actor FakeFRR: FRRInstallation {
    enum Event: Equatable { case load(String), save(String), start(restart: Bool) }

    private(set) var events: [Event] = []
    private(set) var saved: String?
    private let missing: String?
    private let daemons: Set<String>
    private let version: String
    private var failure: (text: String, error: FRRError)?
    private var savesFail = false
    private(set) var enabled: String
    private(set) var routesAreProtected = false
    private let neighbors: [FRRSession]

    init(
        saved: String?, missingTool: String? = nil, daemons: Set<String> = ["zebra", "bgpd", "bfdd"],
        version: String = "10.5.1", enabled: String = "bgpd=no\nospfd=no\nbfdd=no\n", neighbors: [FRRSession] = []
    ) {
        self.enabled = enabled
        self.neighbors = neighbors
        self.saved = saved
        missing = missingTool
        self.daemons = daemons
        self.version = version
    }

    func set(saved: String) { self.saved = saved }
    func failSaves(_ fail: Bool) { savesFail = fail }
    func failLoads(containing text: String?, with error: FRRError) { failure = text.map { ($0, error) } }

    func missingTool() -> String? { missing }
    func runningDaemons() -> Set<String> { daemons }
    func runningConfig() -> String { "frr version \(version)\n" }
    func savedConfig() -> String? { saved }

    func saveConfig(_ config: String) throws {
        if savesFail { throw FRRError.unavailable("disk full") }
        saved = config
        events.append(.save(config))
    }

    func load(_ config: String) throws {
        events.append(.load(config))
        if let failure, config.contains(failure.text) { throw failure.error }
    }

    func protectRoutes() { routesAreProtected = true }
    func enabledDaemons() -> String { enabled }
    func saveEnabledDaemons(_ text: String) { enabled = text }
    func startService(restart: Bool) { events.append(.start(restart: restart)) }
    func sessions() -> [FRRSession] { neighbors }
}

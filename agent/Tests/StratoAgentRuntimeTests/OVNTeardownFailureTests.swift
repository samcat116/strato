#if os(Linux)
import Foundation
import Logging
import NIOCore
import NIOPosix
import StratoAgentCore
import StratoShared
import Synchronization
import SwiftOVN
import Testing

@testable import StratoAgentRuntime

/// STR-377 (#1510): an OVN topology removal is successful only when its target
/// is confirmed absent. These tests inject faults at the real runtime/OVN
/// boundary, a `NetworkServiceLinux` driving a real `OVNManager` over TCP
/// against a scripted northbound stub, rather than through a fake actuator
/// that already throws.
@Suite("OVN teardown failures", .timeLimit(.minutes(1)))
final class OVNTeardownFailureTests {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    deinit {
        // Asynchronously: a blocking shutdown from a deinit on an event loop
        // thread would deadlock. This also closes the stub servers.
        group.shutdownGracefully { _ in }
    }

    /// One removal adapter, the stub row it targets, and anything that has to
    /// be in place for that removal to proceed.
    struct Removal: CustomTestStringConvertible, Sendable {
        let name: String
        let table: String
        let row: String
        let remove: @Sendable (NetworkServiceLinux) async throws -> Void

        var testDescription: String { name }

        static let all: [Removal] = [
            Removal(
                name: "removeSwitchRouterPort", table: FakeNorthbound.switchPorts, row: "lsp-rtr-net",
                remove: { try await $0.removeSwitchRouterPort(name: "lsp-rtr-net") }),
            Removal(
                name: "removeServiceLocalPort", table: FakeNorthbound.switchPorts, row: "lsp-md-net",
                remove: { try await $0.removeServiceLocalPort(name: "lsp-md-net") }),
            Removal(
                name: "removeRouterPort", table: FakeNorthbound.routerPorts, row: "lrp-net",
                remove: { try await $0.removeRouterPort(name: "lrp-net") }),
            Removal(
                name: "removeExternalSwitch", table: FakeNorthbound.switches, row: "ls-ext-p",
                remove: { try await $0.removeExternalSwitch(name: "ls-ext-p") }),
            Removal(
                name: "removeRouter", table: FakeNorthbound.routers, row: "lr-p",
                remove: { try await $0.removeRouter(name: "lr-p") }),
        ]
    }

    @Test(
        "A failed removal throws, leaves the row, and succeeds once the fault clears",
        arguments: Removal.all, [FakeNorthbound.Fault.transactionError, .rpcError])
    func failedRemovalIsReportedAndRetried(removal: Removal, fault: FakeNorthbound.Fault) async throws {
        try await withConnectedService { service, northbound in
            northbound.seed(table: removal.table, name: removal.row)
            northbound.inject(fault, onDeleteFrom: removal.table)

            await #expect(throws: (any Error).self) { try await removal.remove(service) }
            #expect(northbound.names(in: removal.table).contains(removal.row))

            // The next level-triggered pass, with the fault gone.
            northbound.clearFaults()
            try await removal.remove(service)
            #expect(!northbound.names(in: removal.table).contains(removal.row))
        }
    }

    @Test("Removing an already absent object is idempotent success", arguments: Removal.all)
    func absentRemovalSucceeds(removal: Removal) async throws {
        try await withConnectedService { service, northbound in
            // Armed so that success can only come from the read confirming
            // absence, never from a delete that happened to go through.
            northbound.inject(.transactionError, onDeleteFrom: removal.table)

            try await removal.remove(service)
            try await removal.remove(service)
            #expect(northbound.names(in: removal.table).isEmpty)
        }
    }

    @Test("A dropped northbound connection during removal is a failure, not absence")
    func disconnectDuringRemovalFails() async throws {
        try await withConnectedService { service, northbound in
            northbound.seed(table: FakeNorthbound.routerPorts, name: "lrp-net")
            northbound.inject(.disconnect, onDeleteFrom: FakeNorthbound.routerPorts)

            await #expect(throws: (any Error).self) { try await service.removeRouterPort(name: "lrp-net") }
            #expect(northbound.names(in: FakeNorthbound.routerPorts) == ["lrp-net"])

            // The manager reconnects on its own; retry the way the next pass would.
            northbound.clearFaults()
            let deadline = ContinuousClock.now + .seconds(20)
            while true {
                do {
                    try await service.removeRouterPort(name: "lrp-net")
                    break
                } catch {
                    if ContinuousClock.now > deadline { throw error }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            #expect(northbound.names(in: FakeNorthbound.routerPorts).isEmpty)
        }
    }

    @Test("A localnet port that cannot be removed keeps the external switch in place")
    func externalSwitchWaitsForItsLocalnetPort() async throws {
        try await withConnectedService { service, northbound in
            northbound.seed(table: FakeNorthbound.switches, name: "ls-ext-p")
            northbound.seed(table: FakeNorthbound.switchPorts, name: "ln-ext-p")
            northbound.inject(.transactionError, onDeleteFrom: FakeNorthbound.switchPorts)

            await #expect(throws: (any Error).self) { try await service.removeExternalSwitch(name: "ls-ext-p") }
            #expect(northbound.names(in: FakeNorthbound.switches) == ["ls-ext-p"])
            #expect(northbound.names(in: FakeNorthbound.switchPorts) == ["ln-ext-p"])

            northbound.clearFaults()
            try await service.removeExternalSwitch(name: "ls-ext-p")
            #expect(northbound.names(in: FakeNorthbound.switches).isEmpty)
            #expect(northbound.names(in: FakeNorthbound.switchPorts).isEmpty)
        }
    }

    @Test("Removal without a northbound connection fails instead of reporting success")
    func removalWithoutConnectionFails() async throws {
        let service = NetworkServiceLinux(logger: Logger(label: "test"))
        for removal in Removal.all {
            await #expect(throws: NetworkError.self) { try await removal.remove(service) }
        }
        await #expect(throws: NetworkError.self) {
            try await service.removeSNAT(router: "lr-p", logicalIP: "10.0.0.0/24")
        }
        await #expect(throws: NetworkError.self) {
            try await service.removeDNAT(router: "lr-p", externalIP: "203.0.113.10")
        }
    }

    /// The issue's sequence end to end: turning external access off requires
    /// removing the uplink; that removal fails at the OVN boundary; the network
    /// must report the failed generation and keep its last converged one, then
    /// converge on the next pass once the fault clears.
    @Test("A failed uplink teardown keeps the network from converging until it succeeds")
    func failedTeardownHoldsConvergence() async throws {
        try await withConnectedService { service, northbound in
            let networkID = UUID()
            func network(generation: Int64, externalAccess: Bool) -> DesiredNetworkState {
                DesiredNetworkState(
                    networkId: networkID, name: "web", subnet: "192.168.1.0/24", gateway: "192.168.1.1",
                    routerKey: "p", externalAccess: externalAccess, generation: generation)
            }
            let converged = network(generation: 1, externalAccess: true)
            let withdrawn = network(generation: 2, externalAccess: false)

            // Generation 1 is live: its uplink exists in the northbound database.
            let live = NetworkReconciler.plan(networks: [converged]).expectedTopology
            #expect(live.externalSwitchNames == ["ls-ext-p"])
            for name in live.externalSwitchNames { northbound.seed(table: FakeNorthbound.switches, name: name) }
            for name in live.routerPortNames { northbound.seed(table: FakeNorthbound.routerPorts, name: name) }
            for name in live.switchRouterPortNames { northbound.seed(table: FakeNorthbound.switchPorts, name: name) }
            #expect(await service.observeNetworks([converged], failures: []).first?.observedGeneration == 1)

            let actuator = TeardownThroughRuntime(service: service, northbound: northbound, live: live)
            northbound.inject(.transactionError, onDeleteFrom: FakeNorthbound.switches)

            let failures = try await NetworkReconciler.reconcile(
                networks: [withdrawn], actuator: actuator, logger: Logger(label: "test"))
            let failure = try #require(failures.first { $0.message.contains("ls-ext-p") })
            #expect(failure.affectedNetworkIds == [networkID])
            #expect(northbound.names(in: FakeNorthbound.switches) == ["ls-ext-p"])

            let failed = try #require(await service.observeNetworks([withdrawn], failures: failures).first)
            #expect(failed.status == .error)
            #expect(failed.observedGeneration == 1)
            #expect(failed.failedGeneration == 2)

            northbound.clearFaults()
            let retried = try await NetworkReconciler.reconcile(
                networks: [withdrawn], actuator: actuator, logger: Logger(label: "test"))
            #expect(retried.isEmpty)
            #expect(northbound.names(in: FakeNorthbound.switches).isEmpty)

            let recovered = try #require(await service.observeNetworks([withdrawn], failures: retried).first)
            #expect(recovered.status == .active)
            #expect(recovered.observedGeneration == 2)
        }
    }

    /// OVN allows two routers with one name, whether Strato made them or not
    /// (#1877).
    @Test("Routers that share a name fail the step instead of crashing the agent")
    func duplicateRouterNames() async throws {
        try await withConnectedService { service, northbound in
            for name in ["twin", "twin", "lr-p", "lr-p"] { northbound.seed(table: FakeNorthbound.routers, name: name) }
            northbound.seed(table: FakeNorthbound.routerPorts, name: "lrp-net")

            func ensurePort(on router: String) async throws {
                try await service.ensureRouterPort(
                    name: "lrp-net", mac: "0a:00:00:00:00:01", cidrs: ["192.0.2.1/24"],
                    switchName: "ls-net", switchPortName: "lsp-rtr-net", router: router)
            }
            let error = await #expect(throws: NetworkError.self) { try await ensurePort(on: "lr-p") }
            #expect(error?.localizedDescription.contains("2 logical routers are named lr-p") == true)
            #expect(northbound.names(in: FakeNorthbound.routerPorts) == ["lrp-net"])

            // Another pair with one name is none of this port's business. The
            // stub keeps no port lists, so the port counts as detached and the
            // step gets as far as replacing it.
            northbound.seed(table: FakeNorthbound.routers, name: "lr-q")
            try? await ensurePort(on: "lr-q")
            #expect(northbound.names(in: FakeNorthbound.routerPorts).isEmpty)
        }
    }

    // MARK: - Harness

    /// Runs `body` against a service connected to a fresh stub, then tears the
    /// stub and the connection down whether or not `body` threw. A listener or
    /// client channel left for the group's shutdown keeps the test process
    /// alive after the run has finished.
    private func withConnectedService(
        _ body: (NetworkServiceLinux, FakeNorthbound) async throws -> Void
    ) async throws {
        let northbound = FakeNorthbound()
        let clients = Mutex<[any Channel]>([])
        let server = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                clients.withLock { $0.append(channel) }
                return channel.pipeline.addHandler(FakeNorthboundHandler(northbound: northbound))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let manager = OVNManager(
            endpoint: .tcp(host: "127.0.0.1", port: server.localAddress?.port ?? 0),
            reconnect: OVSDBReconnectPolicy(initialBackoff: .milliseconds(10), maximumBackoff: .milliseconds(50)),
            eventLoopGroup: group)
        func cleanUp() async {
            try? await manager.disconnect()
            try? await server.close().get()
            for client in clients.withLock({ $0 }) { try? await client.close().get() }
        }
        do {
            try await manager.connect()
            let service = NetworkServiceLinux(logger: Logger(label: "test"))
            await service.useOVNManager(manager)
            try await body(service, northbound)
        } catch {
            await cleanUp()
            throw error
        }
        await cleanUp()
    }
}

extension NetworkServiceLinux {
    fileprivate func useOVNManager(_ manager: OVNManager) {
        ovnManager = manager
        isConnected = true
    }
}

/// A `NetworkActuator` that treats every ensure as done and sends teardown
/// through the real `NetworkServiceLinux` adapters. `observeTopology` reports
/// the previously live objects the stub still holds, so a removal that did not
/// happen is observed again on the next pass, as it would be against OVN.
private struct TeardownThroughRuntime: NetworkActuator {
    let service: NetworkServiceLinux
    let northbound: FakeNorthbound
    let live: ObservedNetworkTopology

    func observeTopology() async throws -> ObservedNetworkTopology {
        ObservedNetworkTopology(
            routerNames: live.routerNames,
            routerPortNames: live.routerPortNames.intersection(northbound.names(in: FakeNorthbound.routerPorts)),
            switchRouterPortNames: live.switchRouterPortNames.intersection(
                northbound.names(in: FakeNorthbound.switchPorts)),
            externalSwitchNames: live.externalSwitchNames.intersection(northbound.names(in: FakeNorthbound.switches)))
    }
    func ensureSwitch(_ desired: DesiredSwitch) async throws {}
    func ensureServiceLocalPort(_ port: DesiredServiceLocalPort) async throws {}
    func removeServiceLocalPort(name: String) async throws { try await service.removeServiceLocalPort(name: name) }
    func ensureRouter(_ router: DesiredRouter) async throws {}
    func ensureRouterPort(_ port: DesiredRouterPort, onRouter routerName: String) async throws {}
    func ensureUplink(for router: DesiredRouter) async throws -> UplinkState { .ready }
    func removeUplinkRoutes(for router: DesiredRouter) async throws {}
    func ensureSNAT(router: DesiredRouter, logicalIP: String) async throws {}
    func removeSNAT(router routerName: String, logicalIP: String) async throws {
        try await service.removeSNAT(router: routerName, logicalIP: logicalIP)
    }
    func ensureDNAT(router routerName: String, rule: DesiredDNATRule) async throws {}
    func removeDNAT(router routerName: String, externalIP: String) async throws {
        try await service.removeDNAT(router: routerName, externalIP: externalIP)
    }
    func removeSwitchRouterPort(name: String) async throws { try await service.removeSwitchRouterPort(name: name) }
    func removeRouterPort(name: String) async throws { try await service.removeRouterPort(name: name) }
    func removeExternalSwitch(name: String) async throws { try await service.removeExternalSwitch(name: name) }
    func removeRouter(name: String) async throws { try await service.removeRouter(name: name) }
    func removeTenantSwitch(name: String) async throws { try await service.removeTenantSwitch(name: name) }
    func observeDNSZones() async throws -> [ObservedDNSZone] { [] }
    func ensureDNSZone(_ write: DNSZoneWrite) async throws {}
    func removeDNSZone(uuid: String) async throws {}
}

/// The rows of a northbound database that teardown touches, keyed by name,
/// with deletes that can be made to fail.
final class FakeNorthbound: Sendable {
    static let switches = "Logical_Switch"
    static let switchPorts = "Logical_Switch_Port"
    static let routers = "Logical_Router"
    static let routerPorts = "Logical_Router_Port"

    enum Fault: Sendable, CustomTestStringConvertible {
        /// The transaction reaches the server and is rejected, as OVSDB does
        /// for a constraint violation. Nothing in it is applied.
        case transactionError
        /// The server answers the request with a JSON-RPC error.
        case rpcError
        /// The connection drops before any answer.
        case disconnect

        var testDescription: String {
            switch self {
            case .transactionError: "transaction error"
            case .rpcError: "RPC error"
            case .disconnect: "disconnect"
            }
        }
    }

    private struct State {
        /// table → uuid → name
        var rows: [String: [String: String]] = [:]
        var deleteFaults: [String: Fault] = [:]
    }

    private let state = Mutex(State())

    func seed(table: String, name: String) {
        state.withLock { $0.rows[table, default: [:]][UUID().uuidString.lowercased()] = name }
    }

    func inject(_ fault: Fault, onDeleteFrom table: String) {
        state.withLock { $0.deleteFaults[table] = fault }
    }

    func clearFaults() {
        state.withLock { $0.deleteFaults = [:] }
    }

    func names(in table: String) -> Set<String> {
        state.withLock { Set(($0.rows[table] ?? [:]).values) }
    }

    enum Reply: Sendable {
        /// The serialized per-operation result array: `Data` rather than
        /// `[Any]`, so the reply can leave the lock.
        case results(Data)
        case rpcError(String)
        case disconnect
    }

    /// Answer one `transact`: RFC 7047 §4.1.3 params are `[database, op...]`.
    /// A transaction is atomic, so a faulted delete applies none of its ops.
    func transact(_ operations: [[String: Any]]) -> Reply {
        state.withLock { state in
            for operation in operations where operation["op"] as? String == "delete" {
                guard let table = operation["table"] as? String,
                    let fault = state.deleteFaults[table],
                    !Self.matching(operation, in: state.rows[table] ?? [:]).isEmpty
                else { continue }
                switch fault {
                case .transactionError:
                    let rejected: [String: Any] = ["error": "constraint violation", "details": "injected by test"]
                    return Self.serialized(
                        operations.map { other -> [String: Any] in
                            let isFaulted = other["op"] as? String == "delete" && other["table"] as? String == table
                            return isFaulted ? rejected : ["count": 0]
                        })
                case .rpcError: return .rpcError("injected by test")
                case .disconnect: return .disconnect
                }
            }
            var results: [Any] = []
            for operation in operations {
                let table = operation["table"] as? String ?? ""
                let rows = state.rows[table] ?? [:]
                let matched = Self.matching(operation, in: rows)
                switch operation["op"] as? String {
                case "select":
                    results.append(["rows": matched.map { Self.row(table: table, uuid: $0, name: rows[$0]!) }])
                case "delete":
                    for uuid in matched { state.rows[table]?[uuid] = nil }
                    results.append(["count": matched.count])
                case "mutate":
                    // Only the parent detach of a delete reaches here; the
                    // stub does not model reference columns.
                    results.append(["count": 0])
                default:
                    results.append([String: Any]())
                }
            }
            return Self.serialized(results)
        }
    }

    private static func serialized(_ results: [Any]) -> Reply {
        .results((try? JSONSerialization.data(withJSONObject: results)) ?? Data("[]".utf8))
    }

    /// The uuids of the rows satisfying every `[column, "==", value]` condition.
    private static func matching(_ operation: [String: Any], in rows: [String: String]) -> [String] {
        let conditions = (operation["where"] as? [[Any]]) ?? []
        return rows.keys.sorted().filter { uuid in
            conditions.allSatisfy { condition in
                guard condition.count == 3, condition[1] as? String == "==" else { return false }
                switch condition[0] as? String {
                case "name": return condition[2] as? String == rows[uuid]
                case "_uuid": return (condition[2] as? [Any])?.last as? String == uuid
                default: return false
                }
            }
        }
    }

    private static func row(table: String, uuid: String, name: String) -> [String: Any] {
        var row: [String: Any] = ["_uuid": ["uuid", uuid], "name": name]
        if table == routerPorts {
            row["mac"] = "0a:00:00:00:00:01"
            row["networks"] = ["set", ["192.0.2.1/24"]]
        }
        return row
    }
}

/// Speaks just enough OVSDB JSON-RPC for `OVNManager`'s reads and deletes.
private final class FakeNorthboundHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let northbound: FakeNorthbound
    private var pending: [UInt8] = []

    init(northbound: FakeNorthbound) {
        self.northbound = northbound
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        pending += buffer.readBytes(length: buffer.readableBytes) ?? []
        while let message = nextMessage() {
            guard let request = (try? JSONSerialization.jsonObject(with: Data(message))) as? [String: Any],
                let method = request["method"] as? String
            else { continue }
            let id = request["id"] ?? NSNull()
            var reply: [String: Any] = ["id": id, "result": [String: Any](), "error": NSNull()]
            switch method {
            case "echo":
                reply["result"] = request["params"] ?? [Any]()
            case "transact":
                let operations = ((request["params"] as? [Any]) ?? []).dropFirst().compactMap { $0 as? [String: Any] }
                switch northbound.transact(Array(operations)) {
                case .results(let results):
                    reply["result"] = (try? JSONSerialization.jsonObject(with: results)) ?? [Any]()
                case .rpcError(let message):
                    reply["result"] = NSNull()
                    reply["error"] = message
                case .disconnect:
                    context.close(promise: nil)
                    return
                }
            default:
                break
            }
            guard let data = try? JSONSerialization.data(withJSONObject: reply) else { continue }
            var out = context.channel.allocator.buffer(capacity: data.count)
            out.writeBytes(data)
            context.writeAndFlush(wrapOutboundOut(out), promise: nil)
        }
    }

    /// Split the next complete top-level JSON object off the stream: OVSDB
    /// frames nothing, so a read may hold part of a request or several.
    private func nextMessage() -> [UInt8]? {
        var depth = 0
        var inString = false
        var escaped = false
        for (index, byte) in pending.enumerated() {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                depth -= 1
                if depth == 0 {
                    let message = Array(pending[...index])
                    pending.removeFirst(index + 1)
                    return message
                }
            default: break
            }
        }
        return nil
    }
}
#endif

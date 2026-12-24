import Testing

@testable import StratoAgentCore

@Suite("Gateway Chassis Plan")
struct GatewayChassisPlanTests {
    typealias Step = GatewayChassisPlan.Step

    private func target(_ chassis: String, _ priority: Int = 1, site: Bool = false) -> GatewayChassisTarget {
        GatewayChassisTarget(chassisName: chassis, priority: priority, isFromSite: site)
    }

    private func row(
        _ chassis: String, _ priority: Int = 1, managed: Bool = true, site: Bool = false
    ) -> GatewayChassisBinding {
        GatewayChassisBinding(
            uuid: "row-\(chassis)", managed: managed, target: target(chassis, priority, site: site))
    }

    /// The bindings after each step, as OVN sees them.
    private func states(after steps: [Step], from existing: [GatewayChassisBinding]) -> [[GatewayChassisBinding]] {
        var rows = existing
        return steps.map { step in
            switch step {
            case .delete(let uuid): rows.removeAll { $0.uuid == uuid }
            case .update(let uuid, let target):
                rows = rows.map { $0.uuid == uuid ? .init(uuid: uuid, managed: true, target: target) : $0 }
            case .create(let target):
                rows.append(.init(uuid: "row-\(target.chassisName)", managed: true, target: target))
            }
            return rows
        }
    }

    /// The hosts that OVN may pick as the gateway.
    private func gateways(_ rows: [GatewayChassisBinding]) -> Set<String> {
        let highest = rows.map(\.target.priority).max()
        return Set(rows.filter { $0.target.priority == highest }.map(\.target.chassisName))
    }

    // MARK: - A site without uplink settings

    private func localSteps(_ existing: [GatewayChassisBinding]) throws -> [Step] {
        let targets = try #require(
            GatewayChassisPlan.targets(routerKey: "p", siteHosts: nil, networkController: "here", existing: existing))
        return GatewayChassisPlan.steps(targets: targets, existing: existing)
    }

    @Test("Without site settings, the network controller's host is the only gateway")
    func localOnly() throws {
        #expect(try localSteps([]) == [.create(target("here"))])
        #expect(try localSteps([row("here")]).isEmpty)
        // The host got a new system-id, or the role moved here.
        #expect(try localSteps([row("old")]) == [.update(uuid: "row-old", target("here"))])
        // The settings were removed.
        #expect(
            try localSteps([row("there", 3, site: true), row("here", 2, site: true)])
                == [.update(uuid: "row-here", target("here")), .delete(uuid: "row-there")])
        #expect(
            try localSteps([row("there", 3, site: true), row("other", 2, site: true)])
                == [.create(target("here")), .delete(uuid: "row-other"), .delete(uuid: "row-there")])
    }

    @Test("An operator's bindings are kept, and a host that has one gets no second")
    func operatorBindings() throws {
        #expect(try localSteps([row("here", 20, managed: false)]).isEmpty)
        #expect(try localSteps([row("there", 0, managed: false)]) == [.create(target("here"))])
        #expect(
            GatewayChassisPlan.steps(
                targets: [target("a", 3, site: true), target("b", 2, site: true)],
                existing: [row("a", 20, managed: false), row("c", 5, managed: false)])
                == [.create(target("b", 2, site: true))])
    }

    // MARK: - The order of a site's gateway hosts

    private let projects = (0..<300).map { "project-\($0)" }

    private func firstChoices(_ hosts: Set<String>, controller: String = "nc") -> [String: String] {
        Dictionary(
            uniqueKeysWithValues: projects.map {
                ($0, GatewayChassisPlan.order(routerKey: $0, hosts: hosts, networkController: controller)[0])
            })
    }

    @Test("The first choices are spread over the hosts, and so is the load of one that fails")
    func spread() {
        let first = firstChoices(["a", "b", "c", "d"])
        for host in ["a", "b", "c", "d"] { #expect((50...100).contains(first.values.count { $0 == host })) }

        let second = projects.filter { first[$0] == "a" }.map {
            GatewayChassisPlan.order(routerKey: $0, hosts: ["a", "b", "c", "d"], networkController: "nc")[1]
        }
        #expect(Set(second) == ["b", "c", "d"])
    }

    @Test("A host that joins or leaves moves only the projects that it takes or had")
    func stableOrder() {
        let before = firstChoices(["a", "b", "c"])
        let after = firstChoices(["a", "b", "c", "d"])
        let moved = projects.filter { before[$0] != after[$0] }
        #expect(!moved.isEmpty && moved.count < 110)
        #expect(moved.allSatisfy { after[$0] == "d" })

        for project in projects {
            let order = GatewayChassisPlan.order(routerKey: project, hosts: ["a", "b", "c"], networkController: "nc")
            let without = GatewayChassisPlan.order(routerKey: project, hosts: ["a", "c"], networkController: "nc")
            #expect(without == order.filter { $0 != "b" })
        }
    }

    /// It would otherwise take the gateway and the only means of moving it down
    /// together.
    @Test("The network controller's host is the last resort")
    func controllerLast() {
        #expect(!firstChoices(["a", "nc"]).values.contains("nc"))
        #expect(GatewayChassisPlan.order(routerKey: "p", hosts: ["a", "nc"], networkController: "nc") == ["a", "nc"])
        #expect(GatewayChassisPlan.order(routerKey: "p", hosts: ["nc"], networkController: "nc") == ["nc"])
        let many = GatewayChassisPlan.order(routerKey: "p", hosts: ["a", "b", "c", "d", "nc"], networkController: "nc")
        #expect(many.count == GatewayChassisPlan.maxHosts && !many.contains("nc"))
    }

    // MARK: - A site with two usable gateway hosts

    /// OVN would stop using the one that is left when the other fails.
    @Test("With two usable hosts, a router is bound to one at a time")
    func twoHosts() {
        func host(
            _ existing: [GatewayChassisBinding] = [], current: String? = nil, unreachable: Set<String> = []
        ) -> [GatewayChassisTarget]? {
            GatewayChassisPlan.targets(
                routerKey: "p", siteHosts: ["a", "nc"], networkController: "nc", existing: existing,
                current: current, unreachable: unreachable)
        }
        #expect(host() == [target("a", 3, site: true)])
        #expect(host(unreachable: ["a"]) == [target("nc", 3, site: true)])
        // A sync leaves the gateway where it is. The watch moves it.
        #expect(host([row("nc", 3, site: true)]) == [target("nc", 3, site: true)])
        #expect(host([row("a", 3, site: true)], unreachable: ["a"]) == [target("a", 3, site: true)])
        // From the rows of an older agent, or of a third host that is out now.
        #expect(host([row("a", 3, site: true), row("nc", 2, site: true)]) == [target("a", 3, site: true)])
        #expect(
            host([row("a", 3, site: true), row("nc", 2, site: true)], current: "nc") == [target("nc", 3, site: true)])
        #expect(host([row("b", 3, site: true)], current: "b") == [target("a", 3, site: true)])
    }

    @Test("One row moves to its new host in one step")
    func oneRowMovesInOneStep() {
        #expect(
            GatewayChassisPlan.steps(targets: [target("b", 3, site: true)], existing: [row("a", 3, site: true)])
                == [.update(uuid: "row-a", target("b", 3, site: true))])
        // Not an operator's.
        #expect(
            GatewayChassisPlan.steps(targets: [target("b", 3, site: true)], existing: [row("a", 3, managed: false)])
                == [.create(target("b", 3, site: true))])
    }

    // MARK: - From one order to the next

    @Test("With settings but no usable host, the gateway stays where it is")
    func noUsableHost() {
        func targets(_ existing: [GatewayChassisBinding]) -> [GatewayChassisTarget]? {
            GatewayChassisPlan.targets(routerKey: "p", siteHosts: [], networkController: "here", existing: existing)
        }
        #expect(targets([row("there", 3, site: true)]) == nil)
        #expect(targets([]) == [target("here")])
    }

    @Test(
        "The gateway goes straight to its new host",
        arguments: [
            // From the single binding of an older agent.
            ([("nc", 1)], ["a", "b", "nc"]),
            // A new first choice.
            ([("a", 3), ("b", 2), ("c", 1)], ["d", "a", "b"]),
            // A new standby.
            ([("a", 3), ("b", 2), ("c", 1)], ["a", "d", "b"]),
            // The first choice, or a standby, is taken out.
            ([("a", 3), ("b", 2), ("c", 1)], ["b", "c", "d"]),
            ([("a", 3), ("b", 2), ("c", 1)], ["a", "c"]),
            ([("a", 3), ("b", 2), ("c", 1)], ["d", "a", "c"]),
            ([("a", 3), ("b", 2), ("c", 1)], ["d", "b", "e"]),
            ([("a", 3), ("b", 2)], ["c", "d"]),
            // The network controller moves from one gateway host to another.
            ([("a", 3), ("b", 2), ("c", 1)], ["c", "b", "a"]),
        ] as [([(String, Int)], [String])])
    func movesStraight(existing: [(String, Int)], order: [String]) {
        let rows = existing.map { row($0.0, $0.1, site: $0.0 != "nc") }
        let targets = order.enumerated().map { target($1, GatewayChassisPlan.maxHosts - $0, site: true) }
        let states = states(after: GatewayChassisPlan.steps(targets: targets, existing: rows), from: rows)

        for state in states {
            #expect(!state.isEmpty)
            #expect(gateways(state).isSubset(of: [existing[0].0, order[0]]))
        }
        let final = states.last ?? []
        #expect(final.map(\.target).sorted { $0.priority > $1.priority } == targets)
        #expect(GatewayChassisPlan.steps(targets: targets, existing: final).isEmpty)
    }

    // MARK: - Other questions

    @Test("gateway chassis row name matches ovn-nbctl's <port>-<chassis> convention")
    func rowNaming() {
        let name = OVNNaming.gatewayChassisName(portName: "lrp-ext-abc", chassis: "4b0e-sys")
        #expect(name == "lrp-ext-abc-4b0e-sys")
    }

    @Test("Another chassis that is a gateway on its own account keeps serving the port")
    func servedElsewhere() {
        func servedElsewhere(_ rows: GatewayChassisBinding...) -> Bool {
            GatewayChassisPlan.isServedElsewhere(localChassis: "here", existing: rows)
        }
        #expect(!servedElsewhere())
        #expect(!servedElsewhere(row("here")))
        #expect(servedElsewhere(row("there")))
        #expect(servedElsewhere(row("here"), row("there", managed: false)))
        #expect(!servedElsewhere(row("here", 3, site: true), row("there", 2, site: true)))
    }
}

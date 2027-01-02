#if os(Linux)
import SwiftOVN
import Testing

@testable import StratoAgentRuntime

@Suite("Network service topology")
struct NetworkServiceLinuxTopologyTests {
    private func isSettled(_ routers: [(name: String, ports: [String])]) -> Bool {
        NorthboundPassReads.RouterIndex(routers.map { OVNLogicalRouter(name: $0.name, ports: $0.ports) })
            .hasPort("port-uuid", onlyOn: "desired")
    }

    @Test("Router-port parent drift includes missing, wrong, and multiple parents")
    func routerPortParentDrift() {
        #expect(isSettled([("desired", ["port-uuid"])]))
        #expect(!isSettled([]))
        #expect(!isSettled([("old", ["port-uuid"])]))
        #expect(!isSettled([("desired", ["port-uuid"]), ("old", ["port-uuid"])]))
    }

    @Test("Unrelated routers that share a name don't affect a port's parent")
    func duplicateRouterNames() {
        #expect(isSettled([("", []), ("", ["other"]), ("twin", []), ("twin", []), ("desired", ["port-uuid"])]))
        #expect(!isSettled([("desired", ["port-uuid"]), ("desired", ["port-uuid"])]))
    }
}
#endif

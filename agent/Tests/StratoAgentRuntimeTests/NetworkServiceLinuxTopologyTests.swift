import Testing

@testable import StratoAgentRuntime

@Suite("Network service topology")
struct NetworkServiceLinuxTopologyTests {
    @Test("Router-port parent drift includes missing, wrong, and multiple parents")
    func routerPortParentDrift() {
        let portUUID = "port-uuid"

        #expect(
            !NetworkServiceLinux.routerPortNeedsReparent(
                portUUID: portUUID,
                desiredRouter: "desired",
                routers: [("desired", [portUUID])]))
        #expect(
            NetworkServiceLinux.routerPortNeedsReparent(
                portUUID: portUUID,
                desiredRouter: "desired",
                routers: []))
        #expect(
            NetworkServiceLinux.routerPortNeedsReparent(
                portUUID: portUUID,
                desiredRouter: "desired",
                routers: [("old", [portUUID])]))
        #expect(
            NetworkServiceLinux.routerPortNeedsReparent(
                portUUID: portUUID,
                desiredRouter: "desired",
                routers: [
                    ("desired", [portUUID]),
                    ("old", [portUUID]),
                ]))
    }

    @Test("Unrelated routers that share a name don't affect a port's parent")
    func duplicateRouterNames() {
        #expect(
            !NetworkServiceLinux.routerPortNeedsReparent(
                portUUID: "port-uuid",
                desiredRouter: "desired",
                routers: [("", []), ("", ["other"]), ("twin", []), ("twin", []), ("desired", ["port-uuid"])]))
        #expect(
            NetworkServiceLinux.routerPortNeedsReparent(
                portUUID: "port-uuid",
                desiredRouter: "desired",
                routers: [("desired", ["port-uuid"]), ("desired", ["port-uuid"])]))
    }
}

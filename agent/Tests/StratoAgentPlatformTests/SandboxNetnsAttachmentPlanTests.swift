import Foundation
import Testing

@testable import StratoAgentCore

/// Unit tests for the sandbox NIC namespace attachment recipe (issue STR-100).
///
/// This suite carries most of the issue's real coverage: `NetworkServiceLinux`
/// lives in the executable target and cannot be imported from tests, so the
/// planner is deliberately where the decisions live and the actor is only its
/// executor. The failure this guards against is not a crash — a
/// wrong-but-plausible sequence produces a NIC that binds on `br-int`, reports
/// healthy, and silently carries no packets.
@Suite("Sandbox netns attachment plan")
struct SandboxNetnsAttachmentPlanTests {

    private static let sandboxId = "0d9f8c6a-3f21-4b0e-9a44-8a1c2f9b7e10"
    private static let netns = "strato-sbx-\(sandboxId)"
    private static let ipPath = "/usr/sbin/ip"
    private static let tcPath = "/usr/sbin/tc"

    private func makePlan(mtu: Int? = 1400, nicIndex: Int = 0) -> SandboxNetnsAttachmentPlan {
        SandboxNetnsAttachmentPlan.plan(
            sandboxId: Self.sandboxId,
            nicIndex: nicIndex,
            netnsName: Self.netns,
            owner: JailOwner(uid: 100_042, gid: 100_043),
            logicalPortName: "sbx-\(Self.sandboxId)",
            mtu: mtu,
            ipBinaryPath: Self.ipPath,
            tcBinaryPath: Self.tcPath,
            bridge: "br-int",
            ovsTimeoutSeconds: 10
        )
    }

    /// Flattens a command list to `"<argv joined>"` strings for order assertions.
    private func argv(_ commands: [NetnsCommand]) -> [String] {
        commands.map { $0.arguments.joined(separator: " ") }
    }

    // MARK: - The verified sequence

    @Test("Host setup creates the namespace and the veth pair, then brings the host end up")
    func hostSetupSequence() {
        let plan = makePlan()
        #expect(
            argv(plan.hostSetup) == [
                "netns add \(Self.netns)",
                "link add \(plan.vethHostName) type veth peer name \(plan.vethPeerName)",
                "link set \(plan.vethHostName) mtu 1400",
                "link set \(plan.vethHostName) up",
            ])
        #expect(plan.hostSetup.allSatisfy { $0.executable == Self.ipPath })
    }

    @Test("The OVS attach binds the veth host end — never the TAP — to the logical port")
    func ovsAttachBindsTheVethHostEnd() {
        let plan = makePlan()
        #expect(
            plan.ovsAttach == [
                "--timeout=10", "--may-exist", "add-port", "br-int", plan.vethHostName,
                "--", "set", "Interface", plan.vethHostName,
                "external_ids:iface-id=sbx-\(Self.sandboxId)",
            ])
        // The whole point of the recipe: the device OVS owns never moves
        // namespaces, so the TAP must not appear in the bridge transaction.
        #expect(!plan.ovsAttach.contains(plan.tapName))
    }

    @Test("The namespace setup moves the peer in, then creates the TAP owned by the jail uid")
    func namespaceSetupSequence() {
        let plan = makePlan()
        let peer = plan.vethPeerName
        let tap = plan.tapName
        #expect(
            argv(plan.namespaceSetup) == [
                "link set \(peer) netns \(Self.netns)",
                "-n \(Self.netns) link set \(peer) mtu 1400",
                "-n \(Self.netns) link set \(peer) up",
                // Recreated rather than reused, so a device with the wrong owner
                // cannot survive. A jailed Firecracker has dropped CAP_NET_ADMIN by
                // the time it opens the TAP, so only the owner can.
                "-n \(Self.netns) tuntap del dev \(tap) mode tap",
                "-n \(Self.netns) tuntap add dev \(tap) mode tap user 100042 group 100043",
                "-n \(Self.netns) link set \(tap) mtu 1400",
                "-n \(Self.netns) link set \(tap) up",
                "netns exec \(Self.netns) \(Self.tcPath) qdisc replace dev \(peer) clsact",
                "netns exec \(Self.netns) \(Self.tcPath) qdisc replace dev \(tap) clsact",
                // A suspended sandbox keeps its veth, and a TAP can be kept too, both
                // with the last run's filter.
                "netns exec \(Self.netns) \(Self.tcPath) filter del dev \(peer) ingress",
                "netns exec \(Self.netns) \(Self.tcPath) filter del dev \(tap) ingress",
                // Both on the ingress hook: a TAP's ingress is where frames the VMM
                // writes appear. On egress the port would bind and carry nothing.
                "netns exec \(Self.netns) \(Self.tcPath) filter add dev \(tap) ingress protocol all prio 1 "
                    + "matchall action mirred egress redirect dev \(peer)",
                "netns exec \(Self.netns) \(Self.tcPath) filter add dev \(peer) ingress protocol all prio 1 "
                    + "matchall action mirred egress redirect dev \(tap)",
            ])
    }

    /// Restoring a running sandbox realizes its NIC while the old VMM still has
    /// the TAP open. The kernel then refuses both commands and keeps the device.
    @Test("A TAP that a running VMM holds open is kept")
    func heldTAPIsKept() {
        let tuntap = makePlan().namespaceSetup.filter { $0.arguments.contains("tuntap") }
        #expect(tuntap.count == 2)
        for command in tuntap {
            #expect(command.tolerates("ioctl(TUNSETIFF): Device or resource busy"))
            #expect(!command.tolerates("ioctl(TUNSETIFF): Operation not permitted"))
        }
    }

    // MARK: - MTU

    @Test("No MTU commands when the network sets none, or one that isn't positive", arguments: [nil, 0, -1])
    func mtuAbsentWhenUnset(mtu: Int?) {
        let plan = makePlan(mtu: mtu)
        #expect((plan.hostSetup + plan.namespaceSetup).allSatisfy { !$0.arguments.contains("mtu") })
    }

    // MARK: - Teardown

    @Test("Teardown removes the OVS port, the host veth, and the namespace, in that order")
    func teardownOrder() {
        let plan = makePlan()
        #expect(plan.ovsDetach == ["--timeout=10", "--if-exists", "del-port", "br-int", plan.vethHostName])
        // Deleting one end of a veth pair destroys its peer, and with it the
        // devices and filters inside. So nothing here enters the namespace, which
        // may already be gone.
        #expect(
            argv(plan.teardown) == [
                "link del \(plan.vethHostName)",
                "netns del \(Self.netns)",
            ])
    }

    @Test("Only the namespace-owning NIC deletes the namespace")
    func namespaceDeletionIsScopedToOneNIC() {
        // Namespace lifetime belongs to the jail, not to any one NIC. A
        // multi-NIC sandbox must not have NIC 0's teardown pull the namespace
        // out from under NIC 1 — or, if a single-NIC detach ever exists, out
        // from under a running jailed VMM.
        let owning = SandboxNetnsAttachmentPlan.teardownCommands(
            sandboxId: Self.sandboxId, nicIndex: 0, netnsName: Self.netns,
            ipBinaryPath: Self.ipPath, bridge: "br-int", ovsTimeoutSeconds: 10,
            deletesNamespace: true)
        let secondary = SandboxNetnsAttachmentPlan.teardownCommands(
            sandboxId: Self.sandboxId, nicIndex: 1, netnsName: Self.netns,
            ipBinaryPath: Self.ipPath, bridge: "br-int", ovsTimeoutSeconds: 10,
            deletesNamespace: false)

        #expect(argv(owning.commands).contains { $0.hasPrefix("netns del") })
        #expect(!argv(secondary.commands).contains { $0.hasPrefix("netns del") })
        // Both still remove their own veth, and therefore their own peer.
        #expect(owning.commands.first?.arguments.first == "link")
        #expect(secondary.commands.first?.arguments.first == "link")
        #expect(owning.ovsDetach != secondary.ovsDetach)
    }

    @Test("Teardown derives the same devices whether or not a full plan was built")
    func teardownMatchesThePlan() {
        // The two factories must never drift: a teardown built from the sandbox
        // id alone (the config-free cleanup path) has to target exactly what the
        // create plan produced, or cleanup silently misses the real devices.
        for nicIndex in 0..<3 {
            let plan = makePlan(nicIndex: nicIndex)
            let standalone = SandboxNetnsAttachmentPlan.teardownCommands(
                sandboxId: Self.sandboxId, nicIndex: nicIndex, netnsName: Self.netns,
                ipBinaryPath: Self.ipPath, bridge: "br-int", ovsTimeoutSeconds: 10,
                deletesNamespace: true)
            #expect(standalone.ovsDetach == plan.ovsDetach)
            #expect(argv(standalone.commands) == argv(plan.teardown))
        }
    }

    @Test("Teardown tolerates devices and namespaces that are already gone")
    func teardownIsIdempotent() {
        let plan = makePlan()
        #expect(plan.teardown[0].tolerates("Cannot find device \"\(plan.vethHostName)\""))
        #expect(
            plan.teardown[1].tolerates("Cannot remove namespace file \"/var/run/netns/x\": No such file or directory"))
    }

    @Test("Create tolerates exactly the re-run failures, and nothing else")
    func createIdempotencyTolerances() {
        let plan = makePlan()
        let namespaceAdd = plan.hostSetup[0]
        let vethAdd = plan.hostSetup[1]
        #expect(namespaceAdd.tolerates("Cannot create namespace file \"/var/run/netns/x\": File exists"))
        #expect(vethAdd.tolerates("RTNETLINK answers: File exists"))
        // Moving an already-moved peer is benign; the in-namespace commands
        // that follow prove the device really is there.
        #expect(plan.namespaceSetup[0].tolerates("Cannot find device \"\(plan.vethPeerName)\""))
        // There is no TAP to delete on a first create.
        #expect(plan.namespaceSetup[3].arguments.contains("tuntap"))
        #expect(plan.namespaceSetup[3].tolerates("Cannot find device \"\(plan.tapName)\""))
        // A genuine privilege failure must never be swallowed.
        #expect(!namespaceAdd.tolerates("Operation not permitted"))
        #expect(!vethAdd.tolerates("Operation not permitted"))
        #expect(!plan.namespaceSetup[0].tolerates("Operation not permitted"))
    }

    // MARK: - Names

    @Test("The plan's devices have the names every other path derives for the NIC", arguments: 0..<4)
    func deviceNamesAreTheSharedOnes(nicIndex: Int) {
        let plan = makePlan(nicIndex: nicIndex)
        let names = sandboxNICDeviceNames(sandboxId: Self.sandboxId, nicIndex: nicIndex)
        #expect(plan.tapName == names.tap)
        #expect(plan.vethHostName == names.vethHost)
        #expect(plan.vethPeerName == names.vethPeer)
    }
}

/// `ovs-vsctl show` keeps a `Port`/`Interface` row alive after its device has
/// become unusable, so the row proves nothing. These parse the two columns that
/// do (issue STR-100, measurement from STR-99).
@Suite("OVS interface binding readback")
struct OVSInterfaceBindingTests {

    @Test("A bound port reports a positive ofport and an empty error column")
    func boundPort() {
        let binding = OVSInterfaceBinding.parse("5\n[]\n")
        #expect(binding.ofport == 5)
        #expect(binding.error == nil)
        #expect(binding.isBound)
    }

    @Test("The silent failure after a namespace move is recognized as unbound")
    func devicePresentInOVSDBButGone() {
        let binding = OVSInterfaceBinding.parse(
            "-1\n\"could not open network device tapabc (No such device)\"\n")
        #expect(binding.ofport == -1)
        #expect(binding.error == "could not open network device tapabc (No such device)")
        #expect(!binding.isBound)
    }

    @Test("An error alongside a plausible ofport still counts as unbound")
    func errorDominatesOfport() {
        #expect(!OVSInterfaceBinding.parse("3\n\"boom\"").isBound)
    }

    @Test("Missing or unparseable output is unbound, never optimistically bound")
    func missingOutput() {
        #expect(!OVSInterfaceBinding.parse("").isBound)
        #expect(!OVSInterfaceBinding.parse("\n\n").isBound)
        #expect(!OVSInterfaceBinding.parse("[]\n[]").isBound)
        #expect(!OVSInterfaceBinding.parse("0\n[]").isBound)
    }
}

import Foundation
import Logging
import NIOConcurrencyHelpers
import StratoShared
import Testing

@testable import StratoAgentSPIFFE

/// When a sandbox's guest is offered its identity (STR-170), with the guest's
/// control channel stood in for by a recorder.
@Suite("Sandbox identity channel", .timeLimit(.minutes(1)))
struct SandboxIdentityChannelTests {
    private let guest = GuestWorkload(kind: GuestWorkload.Kind.sandbox, id: UUID())
    private let source = FakeGuestCredentialSource()
    private let path = "/tmp/strato-sic-\(UUID().uuidString.prefix(8)).sock"
    private let control = FakeGuestControl()

    /// The guest's end of the control channel.
    private final class FakeGuestControl: Sendable {
        struct Wedged: Error {}
        private struct State {
            var requests: [Bool] = []
            var isOpen = false
            var failures = 0
            var unsupported = false
        }
        private let state = NIOLockedValueBox(State())

        var requests: [Bool] { state.withLockedValue { $0.requests } }
        var isOpen: Bool { state.withLockedValue { $0.isOpen } }
        func failNext(_ count: Int) { state.withLockedValue { $0.failures = count } }
        func beTooOld() { state.withLockedValue { $0.unsupported = true } }

        func set(_ open: Bool) throws {
            try state.withLockedValue { state in
                if state.unsupported { throw SandboxIdentityChannel.UnsupportedGuest(controlProtocolVersion: 4) }
                state.requests.append(open)
                if state.failures > 0 {
                    state.failures -= 1
                    throw Wedged()
                }
                state.isOpen = open
            }
        }
    }

    private func makeChannel(
        for guest: GuestWorkload? = nil, meter: GuestIdentityMeter = GuestIdentityMeter(),
        retryInterval: Duration = .milliseconds(20)
    ) -> SandboxIdentityChannel {
        SandboxIdentityChannel(
            guest: guest ?? self.guest, source: source, socketPath: path, owner: nil, meter: meter,
            logger: Logger(label: "test"), retryInterval: retryInterval, recordDelivery: { _ in },
            setGuestSocket: { [control] in try control.set($0) })
    }

    private func eventually(_ condition: () async throws -> Bool) async throws {
        while try await !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    private func health(_ meter: GuestIdentityMeter) -> GuestIdentityKindHealth? {
        meter.health(
            of: [.init(workload: guest, credential: nil, isRefused: false, failingSince: nil)], at: Date()
        )?.sandboxes
    }

    private func isListening() async -> Bool {
        guard let connection = try? await GuestSideConnection.open(path: path) else { return false }
        await connection.close()
        return true
    }

    @Test("With identity off, the guest is told so once and nothing listens")
    func staysClosedWhenOff() async throws {
        let channel = makeChannel()
        await channel.open()
        // An earlier agent may have left the guest's socket open.
        try await eventually { control.requests == [false] }
        #expect(await !isListening())
        await channel.close(guestIsLive: true)
        #expect(control.requests == [false])
    }

    @Test("The meter knows whether the guest can be reached, and that an old one can't")
    func reportsChannel() async throws {
        let meter = GuestIdentityMeter()
        let channel = makeChannel(meter: meter)
        source.publish(.issuing, for: guest)
        await channel.open()
        try await eventually { health(meter)?.channelsConnected == 1 }
        source.publish(.withheld(.disabled), for: guest)
        try await eventually { health(meter)?.channelsMissing == 1 }
        await channel.close(guestIsLive: true)

        control.beTooOld()
        let old = makeChannel(meter: meter)
        source.publish(.issuing, for: guest)
        await old.open()
        try await eventually { health(meter)?.channelsIncompatible == 1 }
        await old.close(guestIsLive: false)
        #expect(health(meter)?.channelsMissing == 1)
    }

    @Test("The guest's socket follows identity being switched on and off")
    func followsSwitch() async throws {
        let channel = makeChannel()
        source.publish(.issuing, for: guest)
        await channel.open()
        try await eventually { control.requests == [true] }
        #expect(await isListening())

        // Being issued, or renewed, is not a switch.
        let credential = try SPIFFETestPKI().makeGuestCredential(for: guest)
        source.publish(.issued(credential), for: guest)
        source.publish(.withheld(.disabled), for: guest)
        try await eventually { control.requests == [true, false] }
        try await eventually { await !isListening() }

        source.publish(.issued(credential), for: guest)
        try await eventually { control.requests == [true, false, true] }
        #expect(await isListening())
        await channel.close(guestIsLive: true)
        #expect(control.requests == [true, false, true, false])
        #expect(await !isListening())
    }

    @Test("A guest that does not answer is asked again")
    func retries() async throws {
        control.failNext(2)
        source.publish(.issuing, for: guest)
        let channel = makeChannel()
        await channel.open()
        try await eventually { control.requests == [true, true, true] }
        await channel.close(guestIsLive: true)
    }

    @Test("Identity switched off and on again while the guest does not answer still opens the channel")
    func opensAfterInterruptedSwitch() async throws {
        source.publish(.issuing, for: guest)
        let channel = makeChannel(retryInterval: .zero)
        await channel.open()
        // Whether "off" is seen, and by whom, is up to the scheduler, so try many times.
        for round in 0..<300 {
            try await eventually { control.isOpen }
            source.publish(.withheld(.disabled), for: guest)
            try await eventually { !control.isOpen }
            control.failNext(.max)
            let asked = control.requests.count
            source.publish(.issuing, for: guest)
            while control.requests.count == asked { await Task.yield() }
            source.publish(.withheld(.disabled), for: guest)
            for _ in 0..<(round % 30) { await Task.yield() }
            source.publish(.issuing, for: guest)
            control.failNext(0)
        }
        try await eventually { control.isOpen }
        await channel.close(guestIsLive: true)
    }

    @Test("A guest from before the channel is left alone")
    func skipsOldGuest() async throws {
        control.beTooOld()
        source.publish(.issuing, for: guest)
        let meter = GuestIdentityMeter()
        let channel = makeChannel(meter: meter)
        await channel.open()
        try await eventually { health(meter)?.channelsIncompatible == 1 }
        #expect(await !isListening())
        await channel.close(guestIsLive: true)
        #expect(control.requests.isEmpty)
    }

    @Test("A wedged guest does not keep a checkpoint waiting, or its connections")
    func closesWithoutGuest() async throws {
        source.publish(.issuing, for: guest)
        let channel = makeChannel()
        await channel.open()
        try await eventually { control.requests == [true] }
        let connection = try await GuestSideConnection.open(path: path)
        #expect(try await connection.hello(.init(role: .stream, forwarderVersion: nil)) == .ready)
        control.failNext(1)
        await channel.close(guestIsLive: true)
        try await connection.waitUntilClosed()
        #expect(await !isListening())
    }

    @Test("A guest about to be destroyed is not consulted")
    func skipsDeadGuest() async throws {
        source.publish(.issuing, for: guest)
        let channel = makeChannel()
        await channel.open()
        try await eventually { control.requests == [true] }
        await channel.close(guestIsLive: false)
        #expect(control.requests == [true])
    }

    @Test("A channel can be closed before it ever opened")
    func closesEarly() async {
        await makeChannel().close(guestIsLive: true)
        let channel = makeChannel()
        await channel.open()
        await channel.close(guestIsLive: true)
        #expect(await !isListening())
    }

    @Test("A fork on the same socket path is served as itself, never as its source")
    func forkIsItself() async throws {
        let pki = try SPIFFETestPKI()
        let fork = GuestWorkload(kind: GuestWorkload.Kind.sandbox, id: UUID())
        let ids = try [guest, fork].map { guest in
            let credential = try pki.makeGuestCredential(for: guest)
            source.publish(.issued(credential), for: guest)
            return credential.identity.uri
        }
        for (workload, id) in zip([guest, fork], ids) {
            let channel = makeChannel(for: workload)
            await channel.open()
            try await eventually { control.requests.last == true }
            #expect(try await GuestWorkloadAPIClient.firstSVID(path: path)?.spiffeID == id)
            await channel.close(guestIsLive: true)
        }
    }
}

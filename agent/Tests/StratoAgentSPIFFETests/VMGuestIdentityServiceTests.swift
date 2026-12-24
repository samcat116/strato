import Foundation
import Logging
import Testing

@testable import StratoAgentSPIFFE

/// Which VM a vsock caller is served as. The listener itself needs a guest on
/// the other side, so these start from the context ID the kernel would report.
@Suite("VM guest identity service", .timeLimit(.minutes(1)))
struct VMGuestIdentityServiceTests {
    private let vm = UUID()

    private func makeService(_ source: any GuestCredentialSource) -> VMGuestIdentityService {
        VMGuestIdentityService(source: source, meter: GuestIdentityMeter(), logger: Logger(label: "test")) {
            [vm] in $0 == 7 ? vm : nil
        }
    }

    @Test("A context ID that is no VM here is served nobody")
    func unknownCaller() async {
        let service = makeService(DisabledGuestCredentialSource())
        // 1 and 2 are the host itself, which anyone on it can dial from.
        for contextID in [1, 2, 8] as [UInt32] { #expect(await service.api(forContextID: contextID) == nil) }
        await service.shutdown()
    }

    @Test("Connections of one VM share a server, ready with its current state")
    func sharesServer() async throws {
        let guest = GuestWorkload(kind: GuestWorkload.Kind.vm, id: vm)
        let source = FakeGuestCredentialSource()
        let credential = try SPIFFETestPKI().makeGuestCredential(for: guest)
        source.publish(.issued(credential), for: guest)
        let service = makeService(source)
        async let a = service.api(forContextID: 7)
        async let b = service.api(forContextID: 7)
        let (first, second) = try await (#require(a), #require(b))
        #expect(first === second)
        #expect(first.guest == guest)
        var states = await first.states().states.makeAsyncIterator()
        #expect(await states.next() == .issued(credential))
        await service.shutdown()
        #expect(await service.api(forContextID: 7) == nil)
    }

    @Test("A VM that comes back after removal starts from the source again")
    func removalForgets() async throws {
        let guest = GuestWorkload(kind: GuestWorkload.Kind.vm, id: vm)
        let source = FakeGuestCredentialSource()
        source.publish(.issuing, for: guest)
        let service = makeService(source)
        let before = try #require(await service.api(forContextID: 7))
        source.finish(guest)
        await service.remove(vmID: vm)
        let after = try #require(await service.api(forContextID: 7))
        #expect(before !== after)
        var states = await after.states().states.makeAsyncIterator()
        #expect(await states.next() == .issuing)
        await service.shutdown()
    }
}

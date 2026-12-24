import Foundation
import Logging

/// One sandbox's way to its identity, for as long as its guest can be talked to
/// (STR-170).
///
/// The sandbox runtime opens this once it has confirmed which guest is running,
/// and closes it before anything that needs the vsock device quiet: a stop, a
/// checkpoint, a restore. A fork therefore gets one only after it has been
/// re-identified, under its own ID, and never inherits its source's.
///
/// While open it follows the credential source. With identity on, the host
/// socket exists and the guest offers a Workload API; with it off, neither does.
public actor SandboxIdentityChannel {
    /// The running guest was built before the identity channel. Only replacing
    /// the sandbox changes that, so it is reported once and not retried.
    public struct UnsupportedGuest: Error {
        let controlProtocolVersion: Int?

        public init(controlProtocolVersion: Int?) { self.controlProtocolVersion = controlProtocolVersion }
    }

    private let api: GuestWorkloadAPI
    private let meter: GuestIdentityMeter
    private let meterID = UUID()
    private let socketPath: String
    private let owner: GuestIdentityListener.Owner?
    private let logger: Logger
    private let retryInterval: Duration
    /// Asks the guest to open or close its Workload API socket. Returning from
    /// a close means the guest has no identity connection left.
    private let setGuestSocket: @Sendable (_ open: Bool) async throws -> Void

    private var following: Task<Void, Never>?
    private var listener: GuestIdentityListener?
    /// Nil until the guest has answered once: an agent that restarted does not
    /// know how its predecessor left it.
    private var guestSocketIsOpen: Bool?

    /// - Parameter socketPath: where the hypervisor connects a guest's dial of
    ///   ``GuestIdentityChannelProtocol/port``.
    public init(
        guest: GuestWorkload, source: any GuestCredentialSource, socketPath: String,
        owner: GuestIdentityListener.Owner?, meter: GuestIdentityMeter = GuestIdentityMeter(), logger: Logger,
        retryInterval: Duration = .seconds(5),
        recordDelivery: @escaping @Sendable (GuestCredential) throws -> Void,
        setGuestSocket: @escaping @Sendable (_ open: Bool) async throws -> Void
    ) {
        self.api = GuestWorkloadAPI(
            guest: guest, source: source, meter: meter, logger: logger, beforeDelivery: recordDelivery)
        self.meter = meter
        self.socketPath = socketPath
        self.owner = owner
        self.retryInterval = retryInterval
        self.setGuestSocket = setGuestSocket
        var logger = logger
        logger[metadataKey: "strato.guest"] = .string(guest.description)
        self.logger = logger
    }

    public func open() {
        guard following == nil else { return }
        following = Task { await follow() }
    }

    /// Close the channel for good. On return nothing of it is left on the vsock
    /// device, and no further credential can reach the guest.
    ///
    /// - Parameter guestIsLive: whether to have the guest close its side first.
    ///   Pointless for one that is about to be destroyed.
    public func close(guestIsLive: Bool) async {
        following?.cancel()
        // Also waits out a request to the guest, which is itself a connection.
        await following?.value
        report(nil)
        if guestIsLive, following != nil, guestSocketIsOpen != false {
            do {
                try await setGuestSocket(false)
            } catch is UnsupportedGuest {
            } catch {
                // Closing the host's side below ends the connections anyway.
                logger.warning(
                    "Guest did not close its identity socket", metadata: ["error": .string("\(error)")])
            }
        }
        await closeListener()
        await api.shutdown()
    }

    private func follow() async {
        await api.start()
        let (id, states) = await api.states()
        // Renewals are the server's business. This follows only on and off.
        var applied: Bool?
        for await state in states {
            let isOn = if case .withheld = state { false } else { true }
            guard isOn != applied else { continue }
            report(nil)
            // The state that interrupts an attempt can itself be replaced before
            // it is read here, so an attempt that was cut short counts for nothing.
            applied = await apply(isOn, unless: { await self.api.isOffering != isOn }) ? isOn : nil
        }
        await api.unsubscribe(id)
    }

    /// Bring both sides to `isOn`, retrying until that works or stops being
    /// what is wanted.
    ///
    /// - Returns: whether it got there, or found a guest that never will.
    private func apply(_ isOn: Bool, unless isStale: () async -> Bool) async -> Bool {
        var hasWarned = false
        while !Task.isCancelled, await !isStale() {
            do {
                // The host listens before the guest offers anything, and stops
                // after it has stopped.
                if isOn, listener == nil {
                    listener = try await GuestIdentityListener.unix(
                        path: socketPath, owner: owner, api: api, logger: logger)
                }
                if guestSocketIsOpen != isOn {
                    let isChange = isOn || guestSocketIsOpen != nil
                    // Unknown until it answers, in case the answer is lost.
                    guestSocketIsOpen = nil
                    try await setGuestSocket(isOn)
                    guestSocketIsOpen = isOn
                    if isChange { logger.info("Sandbox identity channel is \(isOn ? "open" : "off")") }
                }
                if !isOn { await closeListener() }
                report(isOn ? .connected : nil)
                return true
            } catch let error as UnsupportedGuest {
                if isOn {
                    logger.warning(
                        "This sandbox's guest is too old to receive an identity; recreate it from the current guest image",
                        metadata: [
                            "controlProtocolVersion": .string(
                                error.controlProtocolVersion.map(String.init) ?? "unknown")
                        ])
                }
                await closeListener()
                report(isOn ? .incompatible : nil)
                return true
            } catch {
                if !hasWarned, !Task.isCancelled {
                    hasWarned = true
                    logger.warning(
                        "Could not switch the sandbox identity channel yet",
                        metadata: ["on": .stringConvertible(isOn), "error": .string("\(error)")])
                }
                try? await Task.sleep(for: retryInterval)
            }
        }
        return false
    }

    private func report(_ state: GuestIdentityMeter.ChannelState?) {
        meter.channel(meterID, of: api.guest, is: state)
    }

    private func closeListener() async {
        await listener?.close()
        listener = nil
    }
}

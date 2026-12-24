import Foundation
import Logging
import StratoAgentCore
import StratoAgentSPIFFE
import StratoShared

#if os(Linux)
import SwiftFirecracker

/// Pairs each sandbox's long-lived vsock traffic with the times its guest may
/// have any: the log follow and the identity channel (STR-170).
extension FirecrackerSandboxRuntime {
    /// Start what the host keeps open to a running guest. Call only once the
    /// guest has answered under this sandbox's own identity, because that is
    /// what makes it safe to hand it a credential for that identity.
    func openGuestStreams(sandboxId: String) async {
        startLogFollow(sandboxId: sandboxId)
        await openIdentityChannel(sandboxId: sandboxId)
    }

    /// End it again, before the guest is paused, captured or replaced.
    /// Firecracker does not snapshot a vsock device with live connections.
    func drainGuestStreams(sandboxId: String) async {
        await stopLogFollow(sandboxId: sandboxId, retire: false)
        await closeIdentityChannel(sandboxId: sandboxId, guestIsLive: true)
    }

    func openIdentityChannel(sandboxId: String) async {
        guard let managed = sandboxes[sandboxId], let id = UUID(uuidString: sandboxId) else { return }
        if let existing = identityChannels[sandboxId] {
            guard existing.identityNonce != managed.identityNonce else { return }
            // Left by a guest that was replaced without being drained.
            await closeIdentityChannel(sandboxId: sandboxId, guestIsLive: false)
            guard identityChannels[sandboxId] == nil else { return }
        }

        let ledger = credentialLedger
        let version = managed.guestControlProtocolVersion
        let channel = SandboxIdentityChannel(
            guest: GuestWorkload(kind: GuestWorkload.Kind.sandbox, id: id),
            source: guestCredentials,
            socketPath: identitySocketPath(vsockUdsPath: managed.vsockUdsPath),
            owner: managed.jail.map { GuestIdentityListener.Owner(uid: $0.uid, gid: $0.gid) },
            meter: guestIdentityMeter,
            logger: logger,
            recordDelivery: { try ledger.recordDelivery(sandboxId: sandboxId, notAfter: $0.notAfter) },
            setGuestSocket: { [weak self] open in
                guard version == SandboxGuestControlProtocol.identityVersion else {
                    throw SandboxIdentityChannel.UnsupportedGuest(controlProtocolVersion: version)
                }
                try await self?.setGuestIdentitySocket(
                    open: open, udsPath: managed.vsockUdsPath, identityNonce: managed.identityNonce)
            })
        identityChannels[sandboxId] = (managed.identityNonce, channel)
        await channel.open()
    }

    func closeIdentityChannel(sandboxId: String, guestIsLive: Bool) async {
        guard let (_, channel) = identityChannels.removeValue(forKey: sandboxId) else { return }
        await channel.close(guestIsLive: guestIsLive)
    }

    /// Where Firecracker connects a guest's dial of the identity port.
    func identitySocketPath(vsockUdsPath: String) -> String {
        "\(vsockUdsPath)_\(GuestIdentityChannelProtocol.port)"
    }

    private func setGuestIdentitySocket(open: Bool, udsPath: String, identityNonce: String) async throws {
        let response = try await sendControl(.setIdentityChannel(enabled: open), udsPath: udsPath, timeout: 5)
        guard case .identityChannel(let nonce, let enabled) = response, enabled == open else {
            throw GuestControlError.malformed("expected identity_channel, got \(response)")
        }
        guard nonce == identityNonce else {
            throw GuestControlError.identityMismatch(expected: identityNonce, got: nonce)
        }
    }
}

#endif

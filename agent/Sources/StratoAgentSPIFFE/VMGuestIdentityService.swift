import Foundation
import Logging

/// Serves identities to this host's QEMU guests, which all reach the host on
/// one AF_VSOCK port (STR-169).
///
/// Sandboxes do not come through here: each has a socket of its own, opened and
/// closed with the sandbox's other vsock traffic by its runtime.
public actor VMGuestIdentityService {
    private let source: any GuestCredentialSource
    /// The VM that holds a context ID on this host, from the agent's allocator.
    private let vmForContextID: @Sendable (UInt32) async -> UUID?
    private let meter: GuestIdentityMeter
    private let logger: Logger
    /// One per VM that has called, as a task so that calls arriving together
    /// wait for the same server to be ready.
    private var apis: [UUID: Task<GuestWorkloadAPI, Never>] = [:]
    private var listening: Task<Void, Never>?
    private var isShutDown = false

    public init(
        source: any GuestCredentialSource, meter: GuestIdentityMeter = GuestIdentityMeter(), logger: Logger,
        vmForContextID: @escaping @Sendable (UInt32) async -> UUID?
    ) {
        self.source = source
        self.vmForContextID = vmForContextID
        self.meter = meter
        self.logger = logger
    }

    /// Listen, now or as soon as the host can. A host without the vsock module
    /// loaded has no address family to bind in until its first VM starts.
    public func start(retryInterval: Duration = .seconds(30)) {
        guard listening == nil, !isShutDown else { return }
        listening = Task { [logger, weak self] in
            var listener: GuestIdentityListener?
            var lastFailure: String?
            while listener == nil, !Task.isCancelled {
                do {
                    listener = try await GuestIdentityListener.vsock(logger: logger) { [weak self] contextID in
                        await self?.api(forContextID: contextID)
                    }
                    logger.info("Listening for VM guest identity connections")
                } catch {
                    let failure = "\(error)"
                    if failure != lastFailure {
                        logger.warning(
                            "Cannot listen for VM guest identity connections yet",
                            metadata: ["error": .string(failure)])
                    }
                    lastFailure = failure
                    try? await Task.sleep(for: retryInterval)
                }
            }
            // The listener lives as long as this task.
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
            await listener?.close()
        }
    }

    /// Forget a VM that no longer holds its context ID, closing its connections.
    public func remove(vmID: UUID) async {
        await apis.removeValue(forKey: vmID)?.value.shutdown()
    }

    public func presence(vmID: UUID) async -> GuestIdentityPresence {
        await apis[vmID]?.value.presence() ?? .absent
    }

    public func shutdown() async {
        isShutDown = true
        listening?.cancel()
        await listening?.value
        for vmID in apis.keys { await remove(vmID: vmID) }
    }

    func api(forContextID contextID: UInt32) async -> GuestWorkloadAPI? {
        guard let vmID = await vmForContextID(contextID), !isShutDown else { return nil }
        if let existing = apis[vmID] { return await existing.value }
        let api = GuestWorkloadAPI(
            guest: GuestWorkload(kind: GuestWorkload.Kind.vm, id: vmID), source: source, meter: meter, logger: logger)
        let starting = Task {
            await api.start()
            return api
        }
        apis[vmID] = starting
        return await starting.value
    }
}

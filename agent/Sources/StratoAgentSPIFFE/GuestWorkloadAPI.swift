import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import GRPCProtobuf
import Logging
import NIOCore
import NIOPosix
import SPIFFEKit

/// The SPIFFE Workload API for exactly one guest (STR-169).
///
/// The guest is fixed when this is created, from the transport its connections
/// arrive on. Nothing a client sends can name another one: the requests carry no
/// parameters and there is no registry here to look one up in.
///
/// Credentials come from a ``GuestCredentialSource``; this type decides only
/// whether the newest one may still be served, and closes the guest's
/// connections once it may be served nothing at all.
public actor GuestWorkloadAPI {
    public nonisolated let guest: GuestWorkload
    /// Runs before a private key is written to a client. Throwing withholds it.
    private let beforeDelivery: @Sendable (GuestCredential) throws -> Void
    private let source: any GuestCredentialSource
    private nonisolated let meter: GuestIdentityMeter
    private nonisolated let meterID = UUID()
    private let logger: Logger

    /// Already filtered: an issued credential here names this guest and had not
    /// expired when it was set.
    private var state: GuestCredentialState = .withheld(.disabled)
    private var subscribers: [UInt64: AsyncStream<GuestCredentialState>.Continuation] = [:]
    private var nextSubscriber: UInt64 = 0
    private var connections: [ObjectIdentifier: any Channel] = [:]
    private var presenceConnections: [ObjectIdentifier: String?] = [:]
    private var refusedVersion: Int?

    private let intake = GuestConnectionIntake()
    private var serving: Task<Void, Never>?
    private var following: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var firstState: CheckedContinuation<Void, Never>?
    private var isShutDown = false

    /// - Parameter beforeDelivery: for a sandbox, the credential ledger's
    ///   `recordDelivery`, so a checkpoint knows what guest memory may hold.
    public init(
        guest: GuestWorkload,
        source: any GuestCredentialSource,
        meter: GuestIdentityMeter = GuestIdentityMeter(),
        logger: Logger,
        beforeDelivery: @escaping @Sendable (GuestCredential) throws -> Void = { _ in }
    ) {
        self.guest = guest
        self.source = source
        self.meter = meter
        self.beforeDelivery = beforeDelivery
        var logger = logger
        logger[metadataKey: "strato.guest"] = .string(guest.description)
        self.logger = logger
    }

    /// Follow the source and be ready for connections. Returns once the first
    /// state is in, so that no early caller is turned away for want of it.
    public func start() async {
        guard serving == nil, !isShutDown else { return }
        let server = GRPCServer(
            transport: HTTP2ServerTransport.Custom(listenerFactory: intake, config: Self.transportConfig),
            services: [GuestWorkloadAPIService(api: self)])
        serving = Task { [logger, intake] in
            do {
                try await server.serve()
            } catch is CancellationError {
            } catch {
                logger.error("Guest Workload API stopped", metadata: ["error": .string("\(error)")])
            }
            intake.abandon()
        }
        following = Task { [source, guest, weak self] in
            for await state in source.states(for: guest) {
                await self?.receive(state)
            }
            if !Task.isCancelled { await self?.receive(.withheld(.notPlaced)) }
        }
        await withCheckedContinuation { firstState = $0 }
    }

    /// Stop serving and close every connection. Returns once they are closed,
    /// which is what lets a checkpoint follow: Firecracker does not snapshot a
    /// vsock device with live connections.
    public func shutdown() async {
        isShutDown = true
        reportPresence()
        reportFirstState()
        following?.cancel()
        expiry?.cancel()
        for subscriber in subscribers.values { subscriber.finish() }
        subscribers.removeAll()
        await closeConnections()
        guard let serving else { return }
        await intake.close()
        serving.cancel()
        await serving.value
    }

    /// The newest state, then every change. Finishes on shutdown.
    public func states() -> (id: UInt64, states: AsyncStream<GuestCredentialState>) {
        let (stream, continuation) = AsyncStream<GuestCredentialState>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        let id = nextSubscriber
        nextSubscriber += 1
        guard !isShutDown else {
            continuation.finish()
            return (id, stream)
        }
        continuation.yield(state)
        subscribers[id] = continuation
        return (id, stream)
    }

    /// Whether the guest is meant to have a Workload API at all, issued or not.
    var isOffering: Bool {
        if case .withheld = state { return false }
        return !isShutDown
    }

    var subscriberCount: Int { subscribers.count }

    /// A client's subscription, as opposed to a sandbox channel's own.
    nonisolated func streamOpened() { meter.streamOpened(for: guest) }
    nonisolated func streamClosed() { meter.streamClosed(for: guest) }

    public func unsubscribe(_ id: UInt64) {
        subscribers.removeValue(forKey: id)?.finish()
    }

    // MARK: - Connections

    /// Decide on a connection that sent `hello`. An admitted one counts against
    /// the guest's limit and is closed with the others until it closes.
    func admit(
        _ hello: GuestIdentityChannelProtocol.Hello, on channel: any Channel
    ) -> GuestIdentityChannelProtocol.Refusal? {
        guard !isShutDown else { return .notPlaced }
        guard hello.protocolVersion == GuestIdentityChannelProtocol.version,
            GuestIdentityChannelProtocol.Role(rawValue: hello.role) != nil
        else {
            refusedVersion = hello.protocolVersion
            reportPresence()
            return .unsupportedVersion
        }
        refusedVersion = nil
        let isPresence = hello.role == GuestIdentityChannelProtocol.Role.presence.rawValue
        switch state {
        case .withheld(.disabled):
            // Presence carries no identity, and without it a daemon would look
            // missing on every VM whose identity is off.
            if !isPresence { return .disabled }
        case .withheld(.notPlaced): return .notPlaced
        case .issuing, .issued: break
        }
        guard connections.count < GuestIdentityChannelProtocol.maximumConnectionsPerGuest else { return .busy }

        let key = ObjectIdentifier(channel)
        connections[key] = channel
        if isPresence {
            presenceConnections[key] = .some(hello.forwarderVersion)
        }
        reportPresence()
        channel.closeFuture.whenComplete { _ in Task { await self.forget(key) } }
        return nil
    }

    /// Serve the Workload API on an admitted connection. The channel must not
    /// read until this returns.
    func serve(_ channel: any Channel) async throws {
        try await intake.accept(channel)
    }

    private func forget(_ key: ObjectIdentifier) {
        connections.removeValue(forKey: key)
        presenceConnections.removeValue(forKey: key)
        reportPresence()
    }

    /// A sandbox's way in is reported by its ``SandboxIdentityChannel``.
    private func reportPresence() {
        guard guest.kind == .vm else { return }
        let state: GuestIdentityMeter.ChannelState? =
            switch presence() {
            case .connected: .connected
            case .incompatible: .incompatible
            case .absent: nil
            }
        meter.channel(meterID, of: guest, is: isShutDown ? nil : state)
    }

    /// Whether a VM's daemon is there. A sandbox never opens a presence
    /// connection: its init reports its own version on the control channel.
    public func presence() -> GuestIdentityPresence {
        if let version = presenceConnections.values.first { return .connected(forwarderVersion: version) }
        if let refusedVersion { return .incompatible(protocolVersion: refusedVersion) }
        return .absent
    }

    private func closeConnections(keepingPresence: Bool = false) async {
        for (key, channel) in connections where !(keepingPresence && presenceConnections[key] != nil) {
            // Already closed is as good as closed.
            try? await channel.close().get()
        }
    }

    // MARK: - Credentials

    private func receive(_ received: GuestCredentialState) async {
        guard !isShutDown else { return }
        expiry?.cancel()
        expiry = nil

        var accepted = received
        if case .issued(let credential) = received {
            if !credential.belongs(to: guest) {
                logger.error(
                    "Refusing to serve another guest's identity",
                    metadata: ["strato.guest.identity": .string(credential.identity.uri)])
                accepted = .issuing
            } else if credential.notAfter <= Date() {
                accepted = .issuing
            } else {
                expiry = Task { [weak self] in await self?.expire(credential) }
            }
        }

        defer { reportFirstState() }
        guard accepted != state else { return }
        state = accepted
        for subscriber in subscribers.values { subscriber.yield(accepted) }
        if case .withheld(let reason) = accepted {
            logger.info("Guest identity withheld", metadata: ["reason": .string(reason.rawValue)])
            await closeConnections(keepingPresence: reason == .disabled)
        }
    }

    private func reportFirstState() {
        firstState?.resume()
        firstState = nil
    }

    /// Withdraw `credential` when its time is up, for a source that could not
    /// renew it and left it in place.
    private func expire(_ credential: GuestCredential) async {
        // In short steps, because expiry is wall-clock time and the clock a
        // sleep runs on does not follow a corrected host clock.
        while true {
            let remaining = credential.notAfter.timeIntervalSinceNow
            guard remaining > 0 else { break }
            do { try await Task.sleep(for: .seconds(min(remaining, 30))) } catch { return }
        }
        guard state == .issued(credential) else { return }
        logger.warning(
            "Guest identity expired before it was renewed",
            metadata: ["strato.guest.identity": .string(credential.identity.uri)])
        await receive(.issuing)
    }

    /// Whether `credential` may be written to a client now, having recorded
    /// that it is about to be. False once something newer has replaced it.
    ///
    /// On this actor so that records are made one at a time: two streams
    /// recording an old and a new credential at once could leave the old expiry.
    func authorizeDelivery(_ credential: GuestCredential) throws -> Bool {
        guard !isShutDown, state == .issued(credential) else { return false }
        do {
            try beforeDelivery(credential)
        } catch {
            meter.deliveryFailed(for: guest)
            logger.error(
                "Withholding a guest identity that could not be recorded",
                metadata: ["error": .string("\(error)")])
            throw RPCError(code: .unavailable, message: "the host could not record this delivery")
        }
        return true
    }

    private static var transportConfig: HTTP2ServerTransport.Custom<GuestConnectionIntake>.Config {
        var config = HTTP2ServerTransport.Custom<GuestConnectionIntake>.Config.defaults
        // Requests are empty messages, so the guest needs very little room.
        config.rpc.maxRequestPayloadSize = 4 * 1024
        config.http2.maxConcurrentStreams = 16
        return config
    }
}

/// What the host knows of the identity daemon inside a guest.
public enum GuestIdentityPresence: Equatable, Sendable {
    /// Not installed or not running.
    case absent
    case connected(forwarderVersion: String?)
    /// The last one to call speaks a channel version this host does not.
    case incompatible(protocolVersion: Int)
}

// MARK: - RPCs

/// The X.509 part of the SPIFFE Workload API. The other methods answer
/// `UNIMPLEMENTED`, as the specification asks of a server without them.
struct GuestWorkloadAPIService: RegistrableRPCService {
    let api: GuestWorkloadAPI

    private static let service = ServiceDescriptor(fullyQualifiedService: "SpiffeWorkloadAPI")
    static let fetchX509SVID = MethodDescriptor(service: service, method: "FetchX509SVID")
    static let fetchX509Bundles = MethodDescriptor(service: service, method: "FetchX509Bundles")

    func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
            forMethod: Self.fetchX509SVID,
            deserializer: ProtobufDeserializer<Workload_X509SVIDRequest>(),
            serializer: ProtobufSerializer<Workload_X509SVIDResponse>()
        ) { request, _ in
            try Self.requireSecurityHeader(request.metadata)
            return StreamingServerResponse { writer in
                try await stream(to: writer, Self.svidResponse, mayWrite: { try await api.authorizeDelivery($0) })
                return [:]
            }
        }
        router.registerHandler(
            forMethod: Self.fetchX509Bundles,
            deserializer: ProtobufDeserializer<Workload_X509BundlesRequest>(),
            serializer: ProtobufSerializer<Workload_X509BundlesResponse>()
        ) { request, _ in
            try Self.requireSecurityHeader(request.metadata)
            return StreamingServerResponse { writer in
                try await stream(to: writer, Self.bundlesResponse)
                return [:]
            }
        }
    }

    /// Send a message for the current credential and for each later one that
    /// changes it, until the credential is withdrawn or the client leaves.
    private func stream<Message: Sendable & Equatable>(
        to writer: RPCWriter<Message>, _ message: @Sendable (GuestCredential) -> Message,
        mayWrite: @Sendable (GuestCredential) async throws -> Bool = { _ in true }
    ) async throws {
        let (id, states) = await api.states()
        api.streamOpened()
        defer { api.streamClosed() }
        do {
            try await withRPCCancellationHandler {
                var last: Message?
                for await state in states {
                    guard case .issued(let credential) = state, credential.notAfter > Date() else {
                        throw Self.status(for: state)
                    }
                    let next = message(credential)
                    // A renewal does not change the bundles, and a source that
                    // reconnected may repeat itself. Neither is news to a client.
                    guard next != last else { continue }
                    guard try await mayWrite(credential) else { continue }
                    try await writer.write(next)
                    last = next
                }
                throw RPCError(code: .unavailable, message: "the guest identity channel is closing")
            } onCancelRPC: {
                Task { await api.unsubscribe(id) }
            }
        } catch {
            // A stream only ever ends by throwing, for whatever reason.
            await api.unsubscribe(id)
            throw error
        }
    }

    /// `UNAVAILABLE` where trying again can help and `PERMISSION_DENIED` where
    /// there is no identity to give, as the specification has it.
    private static func status(for state: GuestCredentialState) -> RPCError {
        switch state {
        case .issuing, .issued:
            return RPCError(code: .unavailable, message: "no valid identity yet; it is being issued")
        case .withheld:
            return RPCError(code: .permissionDenied, message: "no identity issued")
        }
    }

    /// Required by the specification, so that a page or proxy tricked into
    /// forwarding a request cannot reach the API.
    private static func requireSecurityHeader(_ metadata: Metadata) throws {
        guard Array(metadata[stringValues: "workload.spiffe.io"]) == ["true"] else {
            throw RPCError(code: .invalidArgument, message: "security header missing from request")
        }
    }

    static func svidResponse(_ credential: GuestCredential) -> Workload_X509SVIDResponse {
        var svid = Workload_X509SVID()
        svid.spiffeID = credential.identity.uri
        svid.x509Svid = Data(credential.certificateChain.joined())
        svid.x509SvidKey = Data(credential.privateKey)
        svid.bundle = Data(credential.bundle.joined())
        var response = Workload_X509SVIDResponse()
        response.svids = [svid]
        response.federatedBundles = federatedBundles(credential)
        return response
    }

    static func bundlesResponse(_ credential: GuestCredential) -> Workload_X509BundlesResponse {
        var response = Workload_X509BundlesResponse()
        response.bundles = federatedBundles(credential)
        response.bundles["spiffe://\(credential.identity.trustDomain)"] = Data(credential.bundle.joined())
        return response
    }

    private static func federatedBundles(_ credential: GuestCredential) -> [String: Data] {
        Dictionary(
            uniqueKeysWithValues: credential.federatedBundles.map { ("spiffe://\($0.key)", Data($0.value.joined())) })
    }
}

// MARK: - Transport

/// Feeds gRPC connections that were accepted, and admitted, somewhere else.
///
/// gRPC's own listeners tie a server to an address, and tell a handler nothing
/// about a vsock peer. Here the listener is a pipe nobody writes to: it exists
/// to be the channel gRPC reads connections from.
final class GuestConnectionIntake: HTTP2ServerTransport.ListenerFactory {
    typealias ConnectionChannel = HTTP2ServerTransport.ConnectionConfigurator.ConnectionChannel

    let eventLoopGroup: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton
    private let ready: EventLoopPromise<(any Channel, HTTP2ServerTransport.ConnectionConfigurator)>

    init() { ready = eventLoopGroup.any().makePromise() }

    deinit { abandon() }

    /// Fail connections still waiting for a server that will never listen. Has
    /// no effect once it does.
    func abandon() { ready.fail(ChannelError.ioOnClosedChannel) }

    /// The quiescing handler of `listenerConfigurator` is left out: it expects
    /// to see raw accepted channels, and connections here are closed by
    /// ``GuestWorkloadAPI``, never drained.
    func makeListeningChannel(
        listenerConfigurator: HTTP2ServerTransport.ListenerConfigurator,
        connectionConfigurator: HTTP2ServerTransport.ConnectionConfigurator
    ) async throws -> NIOAsyncChannel<ConnectionChannel, Never> {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw IOError(errnoCode: errno, reason: "pipe") }
        // Owning both ends keeps the read side from ever seeing end-of-file.
        let listener = try await NIOPipeBootstrap(group: eventLoopGroup)
            .takingOwnershipOfDescriptors(input: ends[0], output: ends[1]) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ConnectionChannel, Never>(wrappingChannelSynchronously: channel)
                }
            }
        ready.succeed((listener.channel, connectionConfigurator))
        return listener
    }

    func accept(_ channel: any Channel) async throws {
        let (listener, configurator) = try await ready.futureResult.get()
        try await channel.eventLoop.flatSubmit {
            configurator.configure(channel: channel, tls: .none)
        }.flatMap { connection in
            listener.eventLoop.submit {
                guard listener.isActive else { throw ChannelError.ioOnClosedChannel }
                listener.pipeline.fireChannelRead(connection)
                listener.pipeline.fireChannelReadComplete()
            }
        }.get()
    }

    func close() async {
        // Fails when the server never listened; there is then nothing to close.
        try? await ready.futureResult.flatMap { $0.0.close() }.get()
    }
}

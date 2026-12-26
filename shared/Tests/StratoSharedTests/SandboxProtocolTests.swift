import Foundation
import Testing

@testable import StratoShared

@Suite("Sandbox Protocol Tests")
struct SandboxProtocolTests {

    private func makeFullSpec() -> SandboxSpec {
        SandboxSpec(
            image: "ghcr.io/acme/worker:v3",
            imageDigest: "sha256:6c3c624b58dbbcd3c0dd82b4c53f04194d1247c6eebdaab7c610cf7d66709b3b",
            cpus: 2,
            memoryBytes: 1 << 30,
            entrypoint: ["/usr/bin/worker"],
            cmd: ["--queue", "default"],
            env: ["LOG_LEVEL": "debug", "QUEUE_URL": "amqp://mq"],
            workingDir: "/srv",
            network: NetworkSpec(
                network: "default",
                networkId: Fixtures.uuidB,
                macAddress: "52:54:00:aa:bb:cc",
                ipAddress: "192.168.1.20",
                netmask: "255.255.255.0",
                gateway: "192.168.1.1"
            )
        )
    }

    @Test("The memory sharing scope survives the wire and stored JSON, and its absence does too")
    func memorySharingScopeRoundTrip() throws {
        let scope = UUID()
        for expected in [scope, nil] {
            let spec = SandboxSpec(image: "alpine:3", cpus: 1, memoryBytes: 1 << 28, memorySharingScope: expected)
            let state = DesiredSandboxState(sandboxId: UUID(), spec: spec, desiredStatus: .running, generation: 1)
            let wire = try throughEnvelope(DesiredStateMessage(syncId: "scope", vms: [], sandboxes: [state]))
            #expect(wire._jsonSandboxes.first?._jsonSpec._jsonMemorySharingScope == expected)
            let stored = try JSONDecoder().decode(SandboxSpec.self, from: JSONEncoder().encode(spec))
            #expect(stored._jsonMemorySharingScope == expected)
        }
    }

    @Test("The disk size survives the wire and stored JSON, and its absence does too")
    func diskSizeRoundTrip() throws {
        for expected in [10 << 30, nil] as [Int64?] {
            let spec = SandboxSpec(image: "alpine:3", cpus: 1, memoryBytes: 1 << 28, diskBytes: expected)
            let state = DesiredSandboxState(sandboxId: UUID(), spec: spec, desiredStatus: .running, generation: 1)
            let wire = try throughEnvelope(DesiredStateMessage(syncId: "disk", vms: [], sandboxes: [state]))
            #expect(wire._jsonSandboxes.first?._jsonSpec.optionalDiskBytes == expected)
            let stored = try JSONDecoder().decode(SandboxSpec.self, from: JSONEncoder().encode(spec))
            #expect(stored.optionalDiskBytes == expected)
        }
    }

    @Test("DesiredStateMessage carries sandboxes through the envelope")
    func desiredSandboxRoundTrip() throws {
        let sandboxId = UUID()
        let message = DesiredStateMessage(
            syncId: "sync-sbx",
            vms: [],
            sandboxes: [
                DesiredSandboxState(
                    sandboxId: sandboxId,
                    spec: makeFullSpec(),
                    desiredStatus: .running,
                    generation: 3,
                    registryCredential: RegistryCredential(
                        registry: "ghcr.io",
                        username: "pull-bot",
                        password: "short-lived-token",
                        expiresAt: Fixtures.laterDate,
                        bearer: true
                    )
                )
            ]
        )
        let decoded = try throughEnvelope(message)

        #expect(decoded._jsonSandboxes.count == 1)
        let sandbox = try #require(decoded._jsonSandboxes.first)
        #expect(sandbox._jsonSandboxId == sandboxId)
        #expect(sandbox._jsonDesiredStatus == .running)
        #expect(sandbox._jsonGeneration == 3)
        #expect(sandbox._jsonSpec._jsonImage == "ghcr.io/acme/worker:v3")
        #expect(sandbox._jsonSpec._jsonImageDigest?.hasPrefix("sha256:") == true)
        #expect(sandbox._jsonSpec._jsonCpus == 2)
        #expect(sandbox._jsonSpec._jsonMemoryBytes == 1 << 30)
        #expect(sandbox._jsonSpec._jsonEntrypoint == ["/usr/bin/worker"])
        #expect(sandbox._jsonSpec._jsonCmd == ["--queue", "default"])
        #expect(sandbox._jsonSpec._jsonEnv == ["LOG_LEVEL": "debug", "QUEUE_URL": "amqp://mq"])
        #expect(sandbox._jsonSpec._jsonWorkingDir == "/srv")
        #expect(sandbox._jsonSpec._jsonNetwork?._jsonNetwork == "default")
        #expect(sandbox._jsonSpec._jsonNetwork?._jsonIpAddress == "192.168.1.20")
        #expect(sandbox._jsonRegistryCredential?._jsonRegistry == "ghcr.io")
        #expect(sandbox._jsonRegistryCredential?._jsonUsername == "pull-bot")
        #expect(sandbox._jsonRegistryCredential?._jsonPassword == "short-lived-token")
        #expect(sandbox._jsonRegistryCredential?._jsonExpiresAt == Fixtures.laterDate)
        #expect(sandbox._jsonRegistryCredential?._jsonBearer == true)
    }

    @Test("RegistryCredential requires its authentication mode")
    func registryCredentialRequiresBearer() throws {
        var credential = RegistryCredential(
            registry: "ghcr.io", username: "pull-bot", password: "pw", expiresAt: nil, bearer: false)
        try credential.validateProtocol()
        credential.clearBearer()
        #expect(throws: AgentProtocolDecodeError.self) { try credential.validateProtocol() }
    }

    @Test("Minimal SandboxSpec round-trips: overrides nil, no network, no credential")
    func minimalSpecRoundTrip() throws {
        let state = DesiredSandboxState(
            sandboxId: Fixtures.uuidA,
            spec: SandboxSpec(image: "docker.io/library/alpine:3.20", cpus: 1, memoryBytes: 256 << 20),
            desiredStatus: .stopped,
            generation: 1
        )
        let decoded = try throughProtobuf(state)

        #expect(decoded._jsonSpec._jsonImage == "docker.io/library/alpine:3.20")
        #expect(decoded._jsonSpec._jsonImageDigest == nil)
        #expect(decoded._jsonSpec._jsonEntrypoint == nil)
        #expect(decoded._jsonSpec._jsonCmd == nil)
        #expect(decoded._jsonSpec._jsonEnv.isEmpty)
        #expect(decoded._jsonSpec._jsonWorkingDir == nil)
        #expect(decoded._jsonSpec._jsonNetwork == nil)
        #expect(decoded._jsonRegistryCredential == nil)
        #expect(decoded._jsonDesiredStatus == .stopped)
    }

    @Test("Fork restore reference round-trips in spec and desired state")
    func restoreReferenceRoundTrip() throws {
        let restore = SandboxSnapshotRef(
            snapshotId: Fixtures.uuidA,
            sourceSandboxId: Fixtures.uuidB)
        let state = DesiredSandboxState(
            sandboxId: UUID(),
            spec: SandboxSpec(
                image: "ghcr.io/acme/worker:v3",
                cpus: 2,
                memoryBytes: 1 << 30,
                restoreFrom: restore),
            desiredStatus: .running,
            generation: 1)

        let decoded = try throughProtobuf(state)
        #expect(decoded._jsonSpec._jsonRestoreFrom == restore)
    }

    @Test("Captured facts advertise fork layout and decode legacy omission")
    func snapshotForkLayoutCompatibility() throws {
        let facts = ObservedSnapshotFacts(
            sizeBytes: 10,
            storagePath: "/snapshots/1",
            architecture: .x86_64,
            firecrackerVersion: "1.13.1",
            guestControlProtocolVersion: SandboxGuestControlProtocol.currentVersion,
            forkLayoutVersion: SandboxSnapshotForkLayout.currentVersion)
        let decoded = try roundTrip(facts)
        #expect(decoded._jsonForkLayoutVersion == SandboxSnapshotForkLayout.currentVersion)

        // Every field is optional and absence means "unknown", never "zero":
        // a footprint the agent could not measure must not silently become a
        // free one in quota accounting.
        let legacy = """
            {"sizeBytes":10,"memorySizeBytes":4,"vmstateSizeBytes":2,"rootfsSizeBytes":4,
             "storagePath":"/snapshots/1","firecrackerVersion":"1.13.1","architecture":"x86_64"}
            """
        let sparse = try decodeJSON(ObservedSnapshotFacts.self, from: legacy)
        #expect(sparse._jsonForkLayoutVersion == nil)
        #expect(sparse._jsonCpuTemplate == nil)
        #expect(sparse._jsonSizeBytes == 10)
        #expect(sparse._jsonGuestCredentialNotAfter == nil)
    }

    /// "Held none" and "nobody recorded it" admit and refuse a fork
    /// respectively, so the epoch must not collapse into absence on either
    /// codec: JSON is how the agent persists the facts, Protobuf how it sends
    /// them.
    @Test(
        "A recorded credential expiry survives both codecs, including the epoch",
        arguments: [Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: 1_800_000_000), nil])
    func guestCredentialExpiryRoundTrips(notAfter: Date?) throws {
        let facts = ObservedSnapshotFacts(sizeBytes: 10, guestCredentialNotAfter: notAfter)
        #expect(try roundTrip(facts)._jsonGuestCredentialNotAfter == notAfter)
        let wire = try ObservedSnapshotFacts(serializedBytes: facts.serializedData() as Data)
        #expect(wire._jsonGuestCredentialNotAfter == notAfter)
        #expect(wire.hasGuestCredentialNotAfter == (notAfter != nil))
    }

    @Test("Only guests known to have no identity channel are exempt from the fork fence")
    func identityCapabilityFailsClosed() {
        #expect(!SandboxGuestControlProtocol.canHoldIdentityCredential(SandboxGuestControlProtocol.currentVersion))
        #expect(!SandboxGuestControlProtocol.canHoldIdentityCredential(SandboxGuestControlProtocol.idlePolicyVersion))
        #expect(SandboxGuestControlProtocol.canHoldIdentityCredential(SandboxGuestControlProtocol.identityVersion))
        // So must whatever comes after it, unaided.
        #expect(SandboxGuestControlProtocol.canHoldIdentityCredential(SandboxGuestControlProtocol.identityVersion + 1))
        #expect(SandboxGuestControlProtocol.canHoldIdentityCredential(0))
    }

    @Test("The current desired schema rejects a missing sandbox inventory")
    func desiredSandboxesAreRequired() {
        var missing = DesiredStateMessage(syncId: "s", vms: [])
        missing.clearSandboxes()
        #expect(throws: AgentProtocolDecodeError.self) { try throughEnvelope(missing) }
    }

    @Test("ObservedStateReport carries sandbox observations through the envelope")
    func observedSandboxRoundTrip() throws {
        let report = ObservedStateReport(
            agentId: "agent-1",
            vms: [],
            sandboxes: [
                ObservedSandboxState(
                    sandboxId: Fixtures.uuidA,
                    status: .exited,
                    observedGeneration: 5,
                    exitCode: 137
                ),
                ObservedSandboxState(
                    sandboxId: Fixtures.uuidB,
                    status: .starting,
                    observedGeneration: 0,
                    convergencePhase: "pulling image",
                    lastError: "previous attempt: registry unreachable",
                    failedGeneration: 2,
                    failureClassification: .transient
                ),
            ],
            resources: Fixtures.resources
        )
        let decoded = try throughEnvelope(report)

        #expect(decoded._jsonSandboxes.count == 2)
        #expect(decoded._jsonSandboxes[0]._jsonSandboxId == Fixtures.uuidA)
        #expect(decoded._jsonSandboxes[0]._jsonStatus == .exited)
        #expect(decoded._jsonSandboxes[0]._jsonObservedGeneration == 5)
        #expect(decoded._jsonSandboxes[0]._jsonExitCode == 137)
        #expect(decoded._jsonSandboxes[1]._jsonStatus == .starting)
        #expect(decoded._jsonSandboxes[1]._jsonConvergencePhase == "pulling image")
        #expect(decoded._jsonSandboxes[1]._jsonLastError == "previous attempt: registry unreachable")
        #expect(decoded._jsonSandboxes[1]._jsonFailedGeneration == 2)
        #expect(decoded._jsonSandboxes[1]._jsonFailureClassification == .transient)
        #expect(decoded._jsonSandboxes[1]._jsonExitCode == nil)
    }

    @Test("The current observed schema rejects a missing sandbox inventory")
    func observedSandboxesAreRequired() {
        var missing = ObservedStateReport(agentId: "agent-1", vms: [], resources: Fixtures.resources)
        missing.clearSandboxes()
        #expect(throws: AgentProtocolDecodeError.self) { try throughEnvelope(missing) }
    }

    @Test("DesiredSandboxStatus decoding is strict: unknown values fail the sync")
    func desiredStatusStrictDecoding() throws {
        // Misinterpreting a desired status could stop or delete a running
        // workload, so — like DesiredVMStatus — there is no tolerant fallback.
        #expect(throws: (any Error).self) {
            _ = try decodeJSON(DesiredSandboxStatus.self, from: "\"Hibernated\"")
        }
    }

    @Test("SandboxStatus decoding is tolerant: unknown values become .unknown")
    func observedStatusTolerantDecoding() throws {
        let decoded = try decodeJSON(SandboxStatus.self, from: "\"Snapshotting\"")
        #expect(decoded == .unknown)
    }

    @Test("Desired sandbox status satisfaction mapping")
    func desiredStatusSatisfaction() {
        #expect(DesiredSandboxStatus.running.isSatisfied(by: .running))
        #expect(!DesiredSandboxStatus.running.isSatisfied(by: .stopped))
        #expect(!DesiredSandboxStatus.running.isSatisfied(by: .starting))
        // A workload that ran to completion fulfilled "running" — no restart
        // policy in phase 1, so the reconciler must not relaunch it forever.
        #expect(DesiredSandboxStatus.running.isSatisfied(by: .exited))
        #expect(DesiredSandboxStatus.stopped.isSatisfied(by: .stopped))
        #expect(DesiredSandboxStatus.stopped.isSatisfied(by: .exited))
        #expect(!DesiredSandboxStatus.stopped.isSatisfied(by: .running))
        // Absence is confirmed by omission from the observed set, never by a status.
        for status in SandboxStatus.knownCases {
            #expect(!DesiredSandboxStatus.absent.isSatisfied(by: status))
        }
    }

    @Test("starting and stopping are transitional")
    func transitionalStatuses() {
        #expect(SandboxStatus.starting.isTransitional)
        #expect(SandboxStatus.stopping.isTransitional)
        #expect(!SandboxStatus.running.isTransitional)
        #expect(!SandboxStatus.unknown.isTransitional)
    }
}

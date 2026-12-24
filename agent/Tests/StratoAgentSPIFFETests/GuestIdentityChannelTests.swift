import Foundation
import Logging
import Testing

@testable import StratoAgentSPIFFE

/// The opening handshake and the listener underneath it, seen from the guest.
@Suite("Guest identity channel", .timeLimit(.minutes(1)))
struct GuestIdentityChannelTests {
    typealias Channel = GuestIdentityChannelProtocol

    // MARK: - Handshake

    @Test("The handshake lines are the ones the guest crate speaks")
    func wireFormat() throws {
        let hello = try JSONDecoder().decode(
            Channel.Hello.self,
            from: Data(
                #"{"type":"open","protocol_version":1,"role":"presence","forwarder_version":"0.5.0"}"#.utf8))
        #expect(hello == Channel.Hello(role: .presence, forwarderVersion: "0.5.0"))

        #expect(try Channel.Reply.ready.encodedLine() == Data("{\"type\":\"ready\"}\n".utf8))
        let refused = try JSONSerialization.jsonObject(
            with: Channel.Reply.refused(.unsupportedVersion).encodedLine())
        let fields = try #require(refused as? [String: String])
        #expect(fields["type"] == "refused")
        #expect(fields["reason"] == "unsupported_version")
        #expect(fields["message"]?.isEmpty == false)
    }

    @Test("A channel version or role this host does not know is refused by name")
    func refusesUnknownVersion() async throws {
        try await GuestIdentityHarness.run(state: .issuing) { harness async throws in
            let newer = try await harness.connect()
            #expect(
                try await newer.hello(.init(role: .stream, forwarderVersion: "9", protocolVersion: 2))
                    == .refused(.unsupportedVersion))
            #expect(await harness.api.presence() == .incompatible(protocolVersion: 2))

            let role = try await harness.connect()
            try await role.send(Data("{\"type\":\"open\",\"protocol_version\":1,\"role\":\"admin\"}\n".utf8))
            #expect(try await role.reply() == .refused(.unsupportedVersion))
        }
    }

    @Test(
        "Anything but a hello is hung up on",
        arguments: [
            "GET / HTTP/1.1\r\n",
            "{\"type\":\"close\",\"protocol_version\":1,\"role\":\"stream\"}\n",
            String(repeating: "a", count: 4096),
        ])
    func rejectsGarbage(line: String) async throws {
        try await GuestIdentityHarness.run(state: .issuing) { harness async throws in
            let connection = try await harness.connect()
            try await connection.send(Data(line.utf8))
            await #expect(throws: GuestSideConnection.Unexpected.self) { _ = try await connection.reply() }
        }
    }

    @Test("A hello may arrive in pieces, with client bytes right behind it")
    func toleratesFragments() async throws {
        try await GuestIdentityHarness.run(state: .issuing) { harness async throws in
            let connection = try await harness.connect()
            let line = try JSONEncoder().encode(Channel.Hello(role: .stream, forwarderVersion: nil))
            try await connection.send(line.prefix(10))
            try await Task.sleep(for: .milliseconds(50))
            // The HTTP/2 client preface, then an empty SETTINGS frame.
            try await connection.send(
                line.dropFirst(10) + Data("\nPRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)
                    + Data([0, 0, 0, 4, 0, 0, 0, 0, 0]))
            #expect(try await connection.reply() == .ready)
            // Still open: the server took the preface for what it is.
            try await Task.sleep(for: .milliseconds(100))
            #expect(connection.channel.isActive)
        }
    }

    // MARK: - Presence and limits

    @Test("Presence follows the daemon's connection")
    func reportsPresence() async throws {
        let vm = GuestWorkload(kind: .vm, id: UUID())
        try await GuestIdentityHarness.run(guest: vm, state: .issuing) { harness async throws in
            #expect(await harness.api.presence() == .absent)
            #expect(harness.health?.channelsMissing == 1)
            let connection = try await harness.connect()
            #expect(try await connection.hello(.init(role: .presence, forwarderVersion: "0.5.0")) == .ready)
            #expect(await harness.api.presence() == .connected(forwarderVersion: "0.5.0"))
            #expect(harness.health?.channelsConnected == 1)
            await connection.close()
            while await harness.api.presence() != .absent { try await Task.sleep(for: .milliseconds(10)) }
            #expect(harness.health?.channelsMissing == 1)
        }
    }

    @Test("Switching identity off leaves the daemon's presence, and losing the guest ends it")
    func keepsPresenceWhileDisabled() async throws {
        try await GuestIdentityHarness.run(state: .issuing) { harness async throws in
            let open = GuestIdentityChannelProtocol.Hello(role: .presence, forwarderVersion: "0.5.0")
            let stream = try await harness.connect()
            #expect(try await stream.hello(.init(role: .stream, forwarderVersion: nil)) == .ready)
            let presence = try await harness.connect()
            #expect(try await presence.hello(open) == .ready)

            harness.source.publish(.withheld(.disabled), for: harness.guest)
            try await stream.waitUntilClosed()
            #expect(await harness.api.presence() == .connected(forwarderVersion: "0.5.0"))

            // A daemon that starts while identity is off counts too.
            await presence.close()
            while await harness.api.presence() != .absent { try await Task.sleep(for: .milliseconds(10)) }
            let restarted = try await harness.connect()
            #expect(try await restarted.hello(open) == .ready)
            #expect(await harness.api.presence() == .connected(forwarderVersion: "0.5.0"))

            harness.source.publish(.withheld(.notPlaced), for: harness.guest)
            try await restarted.waitUntilClosed()
            #expect(try await harness.connect().hello(open) == .refused(.notPlaced))
        }
    }

    @Test("A guest over its connection limit is told so, and gets the room back")
    func limitsConnections() async throws {
        try await GuestIdentityHarness.run(state: .issuing) { harness async throws in
            var open: [GuestSideConnection] = []
            for _ in 0..<Channel.maximumConnectionsPerGuest {
                let connection = try await harness.connect()
                #expect(try await connection.hello(.init(role: .stream, forwarderVersion: nil)) == .ready)
                open.append(connection)
            }
            let extra = try await harness.connect()
            #expect(try await extra.hello(.init(role: .stream, forwarderVersion: nil)) == .refused(.busy))

            await open.removeLast().close()
            while true {
                let retry = try await harness.connect()
                if try await retry.hello(.init(role: .stream, forwarderVersion: nil)) == .ready { break }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    @Test("Connections that never say hello are bounded too")
    func limitsSilentConnections() async throws {
        try await GuestIdentityHarness.run(state: .issuing) { harness async throws in
            var silent: [GuestSideConnection] = []
            for _ in 0...(2 * Channel.maximumConnectionsPerGuest) { silent.append(try await harness.connect()) }
            // Accepted on several event loops at once, so any of them can be
            // the one there is no room for.
            while silent.allSatisfy(\.channel.isActive) { try await Task.sleep(for: .milliseconds(10)) }
            #expect(silent.filter { !$0.channel.isActive }.count == 1)
        }
    }

    // MARK: - Socket

    @Test("The socket replaces a stale one and is its owner's alone")
    func bindsPrivately() async throws {
        let api = GuestWorkloadAPI(
            guest: GuestWorkload(kind: .sandbox, id: UUID()), source: DisabledGuestCredentialSource(),
            meter: GuestIdentityMeter(), logger: Logger(label: "test"))
        try await withDirectory { directory in
            let path = directory + "/vsock.sock_1025"
            try Data().write(to: URL(fileURLWithPath: path))
            let listener = try await GuestIdentityListener.unix(
                path: path, owner: .init(uid: getuid(), gid: getgid()), api: api, logger: Logger(label: "test"))
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            #expect(attributes[.type] as? FileAttributeType == .typeSocket)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
            await listener.close()
        }
    }

    #if os(Linux)
    @Test("A jail path longer than sun_path still binds")
    func bindsLongPath() async throws {
        let api = GuestWorkloadAPI(
            guest: GuestWorkload(kind: .sandbox, id: UUID()), source: DisabledGuestCredentialSource(),
            meter: GuestIdentityMeter(), logger: Logger(label: "test"))
        try await withDirectory { directory in
            let deep = directory + "/" + String(repeating: "d", count: 120)
            try FileManager.default.createDirectory(atPath: deep, withIntermediateDirectories: true)
            let listener = try await GuestIdentityListener.unix(
                path: deep + "/vsock.sock_1025", api: api, logger: Logger(label: "test"))
            #expect(FileManager.default.fileExists(atPath: deep + "/vsock.sock_1025"))
            await listener.close()
        }
    }
    #endif

    @Test("A socket directory swapped for a symlink is refused")
    func refusesSymlinkedDirectory() async throws {
        let api = GuestWorkloadAPI(
            guest: GuestWorkload(kind: .sandbox, id: UUID()), source: DisabledGuestCredentialSource(),
            meter: GuestIdentityMeter(), logger: Logger(label: "test"))
        try await withDirectory { directory in
            try FileManager.default.createDirectory(
                atPath: directory + "/elsewhere", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                atPath: directory + "/run", withDestinationPath: directory + "/elsewhere")
            await #expect(throws: (any Error).self) {
                _ = try await GuestIdentityListener.unix(
                    path: directory + "/run/vsock.sock_1025", api: api, logger: Logger(label: "test"))
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory + "/elsewhere").isEmpty)
        }
    }

    private func withDirectory(_ body: (String) async throws -> Void) async throws {
        let directory = "/tmp/strato-gi-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try await body(directory)
    }
}

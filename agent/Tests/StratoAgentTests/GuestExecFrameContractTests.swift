import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

/// The exec admission contract between the Swift host and the Rust guest
/// (STR-381).
///
/// `sandbox-guest/init/tests/fixtures/exec_frame_contract.json` holds the
/// exact lines the production Swift encoder writes for exec and resize at the
/// edges of the guest's `u16` geometry, plus the guest's line ceiling. This
/// suite checks that the encoder still produces those bytes and that admission
/// agrees with them. `sandbox-guest/init/tests/exec_frame_contract.rs` feeds
/// the same lines to the real Rust decoder and framer. To regenerate the
/// fixture after an intentional wire change, run this suite with
/// `STRATO_REGENERATE_EXEC_FRAME_FIXTURE=1`.
@Suite("Guest exec frame contract (STR-381)")
struct GuestExecFrameContractTests {
    private static let fixtureURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // StratoAgentTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // agent
        .deletingLastPathComponent()  // repository root
        .appendingPathComponent("sandbox-guest/init/tests/fixtures/exec_frame_contract.json")

    private static let sessionId = UUID(uuidString: "6F1B7E52-3C0A-4D7E-9B5F-2A4C8D1E0F93")!

    struct Fixture: Codable, Equatable {
        var maxRequestLineBytes: Int
        var cases: [Case]

        struct Case: Codable, Equatable {
            /// What the line is, for a reader of a failing test.
            var name: String
            /// Whether the guest decoder must accept it.
            var guestDecodes: Bool
            /// Whether control-plane admission lets it through.
            var admitted: Bool
            /// The exact line, without its trailing newline.
            var line: String
        }

        enum CodingKeys: String, CodingKey {
            case maxRequestLineBytes = "max_request_line_bytes"
            case cases
        }
    }

    /// Rows/cols at the edges of `u16`, through the production encoder.
    private static func expectedFixture() -> Fixture {
        let admitted = GuestExecFrame.terminalDimensions
        func line(_ request: GuestControlProtocol.Request) -> String {
            String(decoding: request.encodedLine().dropLast(), as: UTF8.self)
        }
        var cases: [Fixture.Case] = []
        for (rows, cols) in [(-1, 80), (0, 80), (24, 80), (65535, 65535), (65536, 80), (24, -1), (24, 65536)] {
            let decodes = (0...65535).contains(rows) && (0...65535).contains(cols)
            let isAdmitted = admitted.contains(rows) && admitted.contains(cols)
            cases.append(
                Fixture.Case(
                    name: "exec rows=\(rows) cols=\(cols)", guestDecodes: decodes, admitted: isAdmitted,
                    line: line(
                        .exec(
                            GuestControlProtocol.ExecRequest(
                                argv: ["/bin/sh"], env: nil, cwd: "/", tty: true, rows: rows, cols: cols,
                                sessionId: sessionId)))))
            cases.append(
                Fixture.Case(
                    name: "resize rows=\(rows) cols=\(cols)", guestDecodes: decodes, admitted: isAdmitted,
                    line: line(.resize(rows: rows, cols: cols))))
        }
        return Fixture(maxRequestLineBytes: GuestExecFrame.maxLineBytes, cases: cases)
    }

    @Test("the encoder still writes the lines the Rust guest is tested against")
    func fixtureMatchesEncoder() throws {
        let expected = Self.expectedFixture()
        if ProcessInfo.processInfo.environment["STRATO_REGENERATE_EXEC_FRAME_FIXTURE"] == "1" {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            var data = try encoder.encode(expected)
            data.append(0x0A)
            try FileManager.default.createDirectory(
                at: Self.fixtureURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: Self.fixtureURL)
        }
        let recorded = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: Self.fixtureURL))
        #expect(recorded.maxRequestLineBytes == expected.maxRequestLineBytes)
        #expect(recorded.cases.map(\.name) == expected.cases.map(\.name))
        for (recordedCase, expectedCase) in zip(recorded.cases, expected.cases) {
            #expect(recordedCase.guestDecodes == expectedCase.guestDecodes, "\(expectedCase.name)")
            #expect(recordedCase.admitted == expectedCase.admitted, "\(expectedCase.name)")
            #expect(try Self.sameLine(recordedCase.line, expectedCase.line), "\(expectedCase.name)")
        }
    }

    /// Foundation's encoder does not promise a key order (on Linux it varies
    /// run to run), so lines are equal when they hold the same JSON object
    /// and have the same length, which is what the guest's decoder and its
    /// byte ceiling each see.
    private static func sameLine(_ a: String, _ b: String) throws -> Bool {
        guard a.utf8.count == b.utf8.count else { return false }
        let objects = try [a, b].map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? NSDictionary
        }
        return objects[0] != nil && objects[0] == objects[1]
    }

    @Test("admission refuses exactly the geometry the guest cannot use")
    func admissionGeometry() {
        #expect(GuestExecFrame.terminalDimensions == 1...65535)
        for value in [-1, 0, 65536] { #expect(!GuestExecFrame.terminalDimensions.contains(value)) }
        for value in [1, 24, 80, 65535] { #expect(GuestExecFrame.terminalDimensions.contains(value)) }
    }

    @Test("the shared exec line is byte-identical to the agent's production line")
    func sharedLineIsProductionLine() throws {
        let request = GuestControlProtocol.ExecRequest(
            argv: ["/usr/bin/env", "a/b"], env: ["PATH": "/usr/bin"], cwd: "/srv", tty: true, rows: 30,
            cols: 100, sessionId: Self.sessionId)
        let shared = GuestExecFrame.execLine(
            argv: request.argv, env: request.env, cwd: request.cwd, tty: request.tty, rows: request.rows,
            cols: request.cols, sessionId: request.sessionId)
        let production = GuestControlProtocol.Request.exec(request).encodedLine()
        #expect(
            try Self.sameLine(
                String(decoding: production, as: UTF8.self), String(decoding: shared, as: UTF8.self)))
        #expect(
            GuestExecFrame.admissionLineBytes(
                argv: request.argv, env: request.env, cwd: request.cwd, tty: true, rows: 30, cols: 100)
                == shared.count)
    }

    /// The counterexample from the issue: a compact body well under the API's
    /// 1 MiB cap whose escaped encoding is far over the guest's frame.
    @Test("escaping is counted: a compact 657 KiB body encodes past the guest frame")
    func escapingExpandsPastTheFrame() throws {
        let slashes = String(repeating: "/", count: 4096)
        let argv = ["/bin/true"] + Array(repeating: slashes, count: 100)
        let env = Dictionary(uniqueKeysWithValues: (0..<64).map { ("K\($0)", slashes) })

        struct Body: Encodable {
            let command: [String]
            let env: [String: String]
            let tty: Bool
            let rows: Int
            let cols: Int
        }
        let compact = JSONEncoder()
        compact.outputFormatting = .withoutEscapingSlashes
        let body = try compact.encode(Body(command: argv, env: env, tty: true, rows: 24, cols: 80))
        #expect(body.count == 672_674)
        #expect(body.count < 1 << 20)

        let withoutSession = GuestControlProtocol.Request.exec(
            GuestControlProtocol.ExecRequest(argv: argv, env: env, tty: true, rows: 24, cols: 80)
        ).encodedLine()
        #expect(withoutSession.count == 1_344_432)
        #expect(
            GuestExecFrame.admissionLineBytes(argv: argv, env: env, cwd: nil, tty: true, rows: 24, cols: 80)
                > GuestExecFrame.maxLineBytes)
    }

    @Test("a line of exactly the guest's ceiling is admitted and one byte more is not")
    func exactBoundary() {
        func bytes(padding: Int) -> Int {
            GuestExecFrame.admissionLineBytes(
                argv: ["/bin/true", String(repeating: "x", count: padding)], env: nil, cwd: nil, tty: false,
                rows: nil, cols: nil)
        }
        let base = bytes(padding: 0)
        let padding = GuestExecFrame.maxLineBytes - base
        #expect(bytes(padding: padding) == GuestExecFrame.maxLineBytes)
        #expect(bytes(padding: padding + 1) == GuestExecFrame.maxLineBytes + 1)

        // The line the agent actually writes once a session id exists is the
        // size admission measured.
        let line = GuestControlProtocol.Request.exec(
            GuestControlProtocol.ExecRequest(
                argv: ["/bin/true", String(repeating: "x", count: padding)], sessionId: UUID())
        ).encodedLine()
        #expect(line.count == GuestExecFrame.maxLineBytes)
    }
}

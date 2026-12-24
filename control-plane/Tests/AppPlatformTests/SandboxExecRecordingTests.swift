import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import App

@Suite("Sandbox exec recording")
struct SandboxExecRecordingTests {
    private func record(_ body: (SandboxExecRecording) -> Void) -> [SandboxExecLogLine] {
        let lines = NIOLockedValueBox<[SandboxExecLogLine]>([])
        body(
            SandboxExecRecording(sandboxID: "sandbox", sessionID: "session") { line in
                lines.withLockedValue { $0.append(line) }
            })
        return lines.withLockedValue { $0 }
    }

    @Test("Chunks become lines per stream, and the unfinished ones are written at the end")
    func joinsChunksIntoLines() {
        let lines = record { recording in
            recording.append(Data("one\ntw".utf8), stream: "stdout")
            recording.append(Data("oops".utf8), stream: "stderr")
            recording.append(Data("o\r\n\nthree".utf8), stream: "stdout")
            recording.finish()
            recording.append(Data("late\n".utf8), stream: "stdout")
        }
        #expect(lines.filter { $0.stream == "stdout" }.map(\.text) == ["one", "two", "", "three"])
        #expect(lines.filter { $0.stream == "stderr" }.map(\.text) == ["oops"])
        #expect(lines.allSatisfy { $0.sandboxID == "sandbox" && $0.sessionID == "session" })
    }

    @Test("Lines written at one instant keep their order")
    func timestampsIncrease() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let lines = record { $0.append(Data("a\nb\nc\n".utf8), stream: "stdout", now: now) }
        let nanos = lines.map { Int64($0.timestamp.timeIntervalSince1970 * 1_000_000_000) }
        #expect(nanos.count == 3)
        #expect(zip(nanos, nanos.dropFirst()).allSatisfy { $0 < $1 })
    }

    @Test("A long line is cut between characters")
    func cutsLongLines() {
        let text = "x" + String(repeating: "é", count: SandboxExecRecording.lineLimit)
        let lines = record { recording in
            recording.append(Data(text.utf8), stream: "stdout")
            recording.finish()
        }
        #expect(lines.count == 3)
        #expect(lines.allSatisfy { $0.text.utf8.count <= SandboxExecRecording.lineLimit })
        #expect(lines.map(\.text).joined() == text)
    }

    @Test("Input and output have separate limits, and the recording says when it stops")
    func stopsAtLimits() {
        let lines = record { recording in
            recording.append(Data(repeating: 0x61, count: SandboxExecRecording.inputLimit + 1), stream: "stdin")
            recording.append(Data("more\n".utf8), stream: "stdin")
            recording.append(Data("result\n".utf8), stream: "stdout")
        }
        let input = lines.filter { $0.stream == "stdin" }.map(\.text)
        #expect(input.dropLast().joined().utf8.count == SandboxExecRecording.inputLimit)
        #expect(input.last == "[Recording stopped: too much input]")
        #expect(lines.filter { $0.stream == "stdout" }.map(\.text) == ["result"])
    }

    @Test("The session id is packed into the line, not added as a label")
    func lokiBatch() throws {
        let lines = record { recording in
            recording.append(Data("say \"hi\"\n".utf8), stream: "stdout")
            recording.append(Data("a/b\n".utf8), stream: "stdout")
        }
        let batch = try LokiService.sandboxExecBatch(lines)
        #expect(batch.streams.count == 1)
        #expect(
            batch.streams[0].stream == [
                "service_name": "strato-agent", "sandbox_id": "sandbox", "stream": "stdout", "source": "exec",
            ])
        #expect(
            batch.streams[0].values.map { $0[1] } == [
                #"{"_entry":"say \"hi\"","session_id":"session"}"#, #"{"_entry":"a/b","session_id":"session"}"#,
            ])
    }

    @Test("Lines of different streams come back in time order")
    func mergesStreams() throws {
        let body = #"""
            {"status":"success","data":{"resultType":"streams","result":[
              {"stream":{"stream":"stderr"},"values":[["1800000000000004000","fourth"],["1800000000000002000","second"]]},
              {"stream":{"stream":"stdout"},"values":[["1800000000000003000","third"],["1800000000000001000","first"]]}]}}
            """#
        let response = try JSONDecoder().decode(LokiQueryResponse.self, from: Data(body.utf8))
        let order = ["first", "second", "third", "fourth"]
        #expect(LokiService.entries(of: response, direction: .forward).map(\.message) == order)
        #expect(LokiService.entries(of: response, direction: .backward).map(\.message) == order.reversed())
    }
}

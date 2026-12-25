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

    @Test("Chunks become whole lines per stream, and the unfinished ones are written at the end")
    func joinsChunksIntoLines() {
        let lines = record { recording in
            recording.append(Data("one\ntw".utf8), stream: "stdout")
            recording.append(Data("oops".utf8), stream: "stderr")
            recording.append(Data("o\r\n\nthree".utf8), stream: "stdout")
            recording.finish()
            recording.append(Data("late\n".utf8), stream: "stdout")
        }
        #expect(lines.filter { $0.stream == "stdout" }.map(\.text) == ["one", "two\n", "three"])
        #expect(lines.filter { $0.stream == "stderr" }.map(\.text) == ["oops"])
        #expect(lines.allSatisfy { $0.sandboxID == "sandbox" && $0.sessionID == "session" })
    }

    @Test("A prompt without a line break is written before its answer")
    func promptComesBeforeAnswer() {
        let lines = record { recording in
            recording.append(Data("Name? ".utf8), stream: "stdout")
            recording.append(Data("st".utf8), stream: "stdin")
            recording.append(Data("rato\n".utf8), stream: "stdin")
            recording.append(Data("Hello\n".utf8), stream: "stdout")
        }
        #expect(lines.map(\.text) == ["Name? ", "strato", "Hello"])
    }

    @Test("Lines that arrive together are one entry, also when they are empty")
    func joinsLines() {
        let lines = record { recording in
            recording.append(Data("a\r\nb\nc\n".utf8), stream: "stdout")
            recording.append(
                Data(repeating: UInt8(ascii: "\n"), count: SandboxExecRecording.outputLimit / 2), stream: "stdout")
        }
        #expect(lines.first?.text == "a\nb\nc")
        #expect(lines.count < 1_000)
        #expect(lines.dropFirst().allSatisfy { $0.text.allSatisfy(\.isNewline) })
    }

    @Test(
        "The largest query fits in a response, whatever was printed",
        // JSON spells a control character in six bytes. 0xFF is not UTF-8.
        arguments: [0x01, 0x0A, 0x22, 0x78, 0xFF] as [UInt8])
    func largestQueryFits(byte: UInt8) throws {
        let lines = record { recording in
            recording.append(Data(repeating: byte, count: SandboxExecRecording.outputLimit), stream: "stdout")
            recording.finish()
        }
        let line = try #require(lines.first)
        #expect(line.text.utf8.count >= SandboxExecRecording.entryLimit)
        // The query unpacks the line, and `unpack` makes the session id a
        // label. Entries of different sessions therefore share no labels.
        var labels = try #require(LokiService.sandboxExecBatch([line]).streams.first).stream
        labels["sandbox_id"] = UUID().uuidString
        labels["session_id"] = UUID().uuidString
        let entry = LokiStreamResult(stream: labels, values: [["1800000000000000000", line.text]])
        let response = LokiQueryResponse(
            status: "success",
            data: LokiData(
                resultType: "streams", result: Array(repeating: entry, count: LokiService.maxQueryEntries)))
        #expect(try JSONEncoder().encode(response).count < LokiService.maxQueryResponseBytes)
    }

    @Test("Entries written at one instant keep their order")
    func timestampsIncrease() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let lines = record { recording in
            for text in ["a\n", "b\n", "c\n"] { recording.append(Data(text.utf8), stream: "stdout", now: now) }
        }
        let nanos = lines.map { Int64($0.timestamp.timeIntervalSince1970 * 1_000_000_000) }
        #expect(nanos.count == 3)
        #expect(zip(nanos, nanos.dropFirst()).allSatisfy { $0 < $1 })
    }

    @Test("A long line is cut between characters")
    func cutsLongLines() {
        let text = "x" + String(repeating: "é", count: SandboxExecRecording.entryLimit)
        let lines = record { recording in
            recording.append(Data(text.utf8), stream: "stdout")
            recording.finish()
        }
        #expect(lines.count == 3)
        #expect(lines.allSatisfy { $0.text.utf8.count <= SandboxExecRecording.entryLimit })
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
}

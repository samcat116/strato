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

    @Test("A burst longer than one query can be read page by page", arguments: [QueryDirection.forward, .backward])
    func pagesThroughBurst(direction: QueryDirection) throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000.25)
        let sent = (0..<1_500).map { "\($0) " + String(repeating: "x", count: 520) }
        // Two commands that write at the same instants.
        let recorded = record { recording in
            for text in sent { recording.append(Data((text + "\n").utf8), stream: "stdout", now: now) }
        }
        let batch = try LokiService.sandboxExecBatch(recorded)
        let times = try #require(batch.streams.first).values.map { Int64($0[0]) ?? 0 }
        let stored = zip(times, recorded).flatMap { time, line in
            ["a", "b"].map { (time: time, session: $0, text: line.text) }
        }

        var read: [String: [String]] = [:]
        var seen: Set<[String]> = []
        var last: Double?
        for _ in 0..<5 {
            let bound = last.map(Date.init(timeIntervalSince1970:))
            let range = LokiService.nanosecondRange(
                start: direction == .forward ? bound : nil, end: direction == .backward ? bound : nil,
                now: now.addingTimeInterval(1))
            var found = stored.filter { range.contains($0.time) }
            if direction == .backward { found.reverse() }
            let page = LokiQueryResponse(
                status: "success",
                data: LokiData(
                    resultType: "streams",
                    result: found.prefix(LokiService.maxQueryEntries).map {
                        LokiStreamResult(stream: ["session_id": $0.session], values: [[String($0.time), $0.text]])
                    })
            ).entries(direction)
            for entry in page {
                let session = entry.labels["session_id"] ?? ""
                guard seen.insert([String(entry.unixTime), session, entry.message]).inserted else { continue }
                read[session, default: []].append(entry.message)
            }
            last = page.last?.unixTime
        }
        let expected = direction == .forward ? sent : sent.reversed()
        #expect(read == ["a": expected, "b": expected])
    }

    @Test("A query's bounds include the times they name")
    func queryBounds() {
        let now = Date(timeIntervalSince1970: 1_800_000_000.5)
        func range(_ start: Double?, _ end: Double?) -> Range<Int64> {
            LokiService.nanosecondRange(
                start: start.map(Date.init(timeIntervalSince1970:)), end: end.map(Date.init(timeIntervalSince1970:)),
                now: now)
        }
        // A whole number of seconds stands for that second.
        #expect(range(1_799_999_990, 1_799_999_999) == 1_799_999_990_000_000_000..<1_800_000_000_000_000_000)
        #expect(range(1_799_999_990.5, 1_799_999_990.5) == 1_799_999_990_499_999_000..<1_799_999_990_500_001_000)
        // The last 24 hours, and a little ahead for an agent whose clock is.
        #expect(range(nil, nil) == 1_799_913_600_499_999_000..<1_800_000_001_500_001_000)
        // Loki would take fewer digits for seconds, and refuse a reversed range.
        #expect(range(0, 0) == 10_000_000_000..<10_000_000_000)
        #expect(range(1_800_000_000, 1_700_000_000).isEmpty)
    }

    @Test("An entry at a whole second can be continued from without its whole second")
    func continuesFromWholeSecond() throws {
        let time: Int64 = 1_799_999_990_000_000_000
        let page = LokiQueryResponse(
            status: "success",
            data: LokiData(
                resultType: "streams", result: [LokiStreamResult(stream: [:], values: [[String(time), "x"]])])
        ).entries(.backward)
        let bound = Date(timeIntervalSince1970: try #require(page.first).unixTime)
        #expect(page.first?.timestamp.ISO8601Format() == "2027-01-15T07:59:50Z")
        let now = bound.addingTimeInterval(60)
        let backward = LokiService.nanosecondRange(start: nil, end: bound, now: now)
        #expect(backward.contains(time))
        #expect(!backward.contains(time + 10_000))
        let forward = LokiService.nanosecondRange(start: bound, end: nil, now: now)
        #expect(forward.contains(time))
        #expect(!forward.contains(time - 10_000))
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

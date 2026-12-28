import Foundation
import Testing

import StratoShared

struct GuestExecOutputBufferTests {
    @Test("Interleaved streams share the byte limit and exact fit is complete")
    func combinedLimit() {
        var output = GuestExecOutputBuffer(byteLimit: 4)
        output.append(Data([1]), to: .stdout)
        output.append(Data([2, 3]), to: .stderr)
        output.append(Data([4]), to: .stdout)
        #expect(output.byteCount == 4)
        #expect(output.stdout == Data([1, 4]))
        #expect(output.stderr == Data([2, 3]))
        #expect(!output.truncated)

        let noBytes = output.append(Data(), to: .stdout)
        let firstOverflow = output.append(Data([5]), to: .stderr)
        let repeatedOverflow = output.append(Data([6]), to: .stdout)
        #expect(!noBytes)
        #expect(firstOverflow)
        #expect(!repeatedOverflow)
        #expect(output.truncated)
        #expect(output.byteCount == 4)
    }

    @Test("A temporary budget across commands can recover without clearing truncation")
    func aggregateLimit() {
        var output = GuestExecOutputBuffer(byteLimit: 3)
        output.append(Data([1, 2]), to: .stderr, availableBytes: 1)
        #expect(output.stderr == Data([1]))
        #expect(output.truncated)

        let blocked = output.append(Data([3]), to: .stdout, availableBytes: 0)
        let resumed = output.append(Data([4, 5, 6]), to: .stdout)
        #expect(!blocked)
        #expect(resumed)
        #expect(output.stdout == Data([4, 5]))
        #expect(output.truncated)
    }

    @Test("Losing a stream changes the snapshot once even without any bytes")
    func incompleteStream() {
        var output = GuestExecOutputBuffer(byteLimit: 0)
        let firstLoss = output.markTruncated()
        let furtherLoss = output.markTruncated()
        #expect(firstLoss)
        #expect(!furtherLoss)
        #expect(output.truncated)
        #expect(output.byteCount == 0)
    }
}

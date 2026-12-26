import Foundation
import Testing

@testable import StratoShared

@Suite("Sandbox file transfer replies")
struct SandboxFileTransferReplyTests {
    /// The same lines as `file_transfers_match_host_contract` in the guest.
    @Test("the guest's lines are understood")
    func guestLines() {
        func reply(_ line: String) -> SandboxFileTransferReply? { .init(line: Data(line.utf8)) }
        #expect(
            reply(#"{"type":"content","format":"file","size":3,"mode":420}"# + "\n")
                == .content(isArchive: false, size: 3, mode: 0o644))
        #expect(
            reply(#"{"type":"content","format":"tar","mode":493}"#) == .content(isArchive: true, size: nil, mode: 0o755)
        )
        #expect(reply(#"{"type":"stored","entries":2}"#) == .stored(entries: 2))
        #expect(reply(#"{"type":"failed","code":"no_space","message":"m"}"#) == .failed(.noSpace, "m"))
        #expect(reply(#"{"type":"failed","code":"new","message":"m"}"#) == .failed(.failed, "m"))
    }

    @Test(
        "replies survive the round trip",
        arguments: [
            SandboxFileTransferReply.content(isArchive: true, size: 1, mode: 0o700), .stored(entries: 0),
            .failed(.notFound, "/a: \"no\"\nsuch file"),
        ])
    func roundTrip(reply: SandboxFileTransferReply) {
        let line = reply.encodedLine()
        #expect(line.filter { $0 == 0x0A }.count == 1)
        #expect(SandboxFileTransferReply(line: line) == reply)
    }

    @Test(
        "anything else is refused",
        arguments: [
            "", "null", "{}", #"{"type":"content","format":"zip","mode":1}"#, #"{"type":"content","format":"file"}"#,
            #"{"type":"content","format":"file","size":-1,"mode":1}"#, #"{"type":"stored"}"#,
            #"{"type":"stored","entries":1}"# + String(repeating: " ", count: SandboxFileTransferReply.maxLineBytes),
        ])
    func refused(line: String) {
        #expect(SandboxFileTransferReply(line: Data(line.utf8)) == nil)
    }
}

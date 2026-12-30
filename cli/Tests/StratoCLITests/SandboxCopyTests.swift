import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import StratoAPIClient
import Synchronization
import Testing

@testable import StratoCLICore

@Suite("Sandbox copy")
struct SandboxCopyTests {
    private static let id = "0b1f3f0e-6a52-4a5e-9f7e-0a4f3c1d2e3f"

    @Test("A colon before the first slash means a path in a sandbox")
    func endpoints() throws {
        #expect(try SandboxCopyEndpoint("\(Self.id):/work/a:b") == .sandbox(id: Self.id, path: "/work/a:b"))
        #expect(try SandboxCopyEndpoint("./notes:today") == .local("./notes:today"))
        #expect(try SandboxCopyEndpoint(".") == .local("."))
        for argument in ["", "web:/work", "\(Self.id):work", "\(Self.id):"] {
            #expect(throws: CLIError.self) { try SandboxCopyEndpoint(argument) }
        }
    }

    @Test(
        "A trailing slash copies into the destination",
        arguments: [
            ("/work", "src", "/work"), ("/work/", "src", "/work/src"), ("/work/", "a/src/", "/work/src"),
            ("/work/", ".", "/work/"), ("/work/", "src/.", "/work/"), ("/", "/", "/"),
        ])
    func destinations(destination: String, source: String, expected: String) {
        #expect(SandboxCopyEndpoint.destination(destination, for: source) == expected)
    }

    @Test("A directory arrives with its contents, modes and links, and comes back the same")
    func directoryRoundTrip() async throws {
        try await withServer(FileStore.answer) { copy, server, directory in
            let source = directory.appendingPathComponent("project")
            let files = FileManager.default
            try files.createDirectory(at: source.appendingPathComponent("sub"), withIntermediateDirectories: true)
            try Data("echo hi".utf8).write(to: source.appendingPathComponent("sub/run.sh"))
            try files.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: source.appendingPathComponent("sub/run.sh").path)
            try files.createSymbolicLink(
                atPath: source.appendingPathComponent("link").path, withDestinationPath: "sub/run.sh")

            let sent = try await copy.upload(source.path, to: "/work/")
            #expect(sent.destination == "/work/project")
            #expect(sent.type == .directory)
            let request = try #require(server.requests.last)
            #expect(request.head.method == .PUT)
            #expect(request.head.uri == "/base/api/sandboxes/\(Self.id)/files?path=/work/project")
            #expect(request.head.headers.first(name: "Content-Type") == "application/x-tar")
            #expect(request.body.count == sent.sizeBytes)

            let back = directory.appendingPathComponent("new/back")
            let received = try await copy.download("/work/project", to: back.path)
            #expect(received.type == .directory)
            #expect(received.destination == back.path)
            #expect(try String(contentsOf: back.appendingPathComponent("link"), encoding: .utf8) == "echo hi")
            // Extraction respects the caller's umask as well as removing group/other writes.
            // Observe the new work directory to avoid changing the process-wide mask.
            let allowed = try #require(try mode(directory))
            #expect(try mode(back.appendingPathComponent("sub/run.sh")) == (0o755 & allowed))
        }
    }

    @Test("What was private in the sandbox stays private, and nothing becomes writable by others")
    func directoryModes() async throws {
        try await withServer { requests, attempt in
            var answer = FileStore.answer(requests, attempt)
            answer.headers["X-File-Mode"] = "0700"
            return answer
        } _: { copy, _, directory in
            let files = FileManager.default
            let source = directory.appendingPathComponent("source")
            try files.createDirectory(at: source.appendingPathComponent("sub"), withIntermediateDirectories: true)
            for (path, contents) in [("open", "1"), ("sub/private", "2")] {
                try Data(contents.utf8).write(to: source.appendingPathComponent(path))
            }
            for (path, mode) in [("open", 0o666), ("sub/private", 0o600), ("sub", 0o777)] {
                try files.setAttributes(
                    [.posixPermissions: mode], ofItemAtPath: source.appendingPathComponent(path).path)
            }
            _ = try await copy.upload(source.path, to: "/work")

            let new = directory.appendingPathComponent("new")
            _ = try await copy.download("/work", to: new.path)
            #expect(try mode(new) == 0o700)
            let allowed = try #require(try mode(directory))
            #expect(try mode(new.appendingPathComponent("open")) == (0o644 & allowed))
            #expect(try mode(new.appendingPathComponent("sub")) == (0o755 & allowed))
            #expect(try mode(new.appendingPathComponent("sub/private")) == 0o600)

            // A directory that was here keeps its mode.
            try files.setAttributes([.posixPermissions: 0o750], ofItemAtPath: new.path)
            _ = try await copy.download("/work", to: new.path)
            #expect(try mode(new) == 0o750)
        }
    }

    @Test("A directory joins what is there, but nothing is written through a link")
    func downloadOverLinks() async throws {
        try await withServer(FileStore.answer) { copy, _, directory in
            let files = FileManager.default
            func make(_ path: String, _ contents: String) throws {
                let file = directory.appendingPathComponent(path)
                try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(contents.utf8).write(to: file)
            }
            func read(_ path: String) throws -> String {
                try String(contentsOf: directory.appendingPathComponent(path), encoding: .utf8)
            }
            func link(_ path: String, to target: String) throws {
                try files.createSymbolicLink(
                    atPath: directory.appendingPathComponent(path).path,
                    withDestinationPath: directory.appendingPathComponent(target).path)
            }
            try make("source/sub/new", "new")
            try make("source/sub/both", "new")
            try make("source/locked/file", "new")
            try make("source/sealed/file", "new")
            let sealed = ["source/locked", "source/sealed", "here/sealed"].map {
                directory.appendingPathComponent($0).path
            }
            for path in sealed.prefix(2) {
                try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path)
            }
            try make("outside/both", "mine")
            try make("here/sub/kept", "kept")
            try make("here/locked/kept", "kept")
            try link("here/sub/both", to: "outside/both")
            _ = try await copy.upload(directory.appendingPathComponent("source").path, to: "/work")

            let here = directory.appendingPathComponent("here")
            let lockedMode = try #require(try mode(here.appendingPathComponent("locked")))
            let allowed = try #require(try mode(directory))
            _ = try await copy.download("/work", to: here.path)
            #expect(try read("here/sub/new") == "new")
            #expect(try read("here/sub/both") == "new")
            #expect(try read("here/sub/kept") == "kept")
            #expect(try read("outside/both") == "mine")
            #expect(try read("here/locked/file") == "new")
            #expect(try mode(here.appendingPathComponent("locked")) == lockedMode)
            #expect(try mode(here.appendingPathComponent("sealed")) == (0o555 & allowed))
            #expect(try files.contentsOfDirectory(atPath: here.path).sorted() == ["locked", "sealed", "sub"])

            // A directory that is a link here is refused, and the rest stays.
            try files.removeItem(at: here.appendingPathComponent("sub"))
            try link("here/sub", to: "outside")
            await #expect(throws: CLIError.self) { try await copy.download("/work", to: here.path) }
            #expect(try files.contentsOfDirectory(atPath: directory.appendingPathComponent("outside").path) == ["both"])
            #expect(try read("outside/both") == "mine")
            #expect(try files.contentsOfDirectory(atPath: here.path).sorted() == ["locked", "sealed", "sub"])
            for path in sealed {
                try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            }
        }
    }

    @Test(
        "Part of the destination may be on another disk",
        .enabled(if: FileManager.default.isWritableFile(atPath: "/dev/shm")))
    func otherDisk() throws {
        let files = FileManager.default
        let name = "strato-\(UUID().uuidString)"
        let (from, to) = ("/dev/shm/" + name, files.temporaryDirectory.path + "/" + name)
        defer { for path in [from, to] { DirectoryMerge.remove(path) } }
        try files.createDirectory(atPath: from + "/new/sub", withIntermediateDirectories: true)
        try files.createDirectory(atPath: to, withIntermediateDirectories: true)
        try Data("1".utf8).write(to: URL(fileURLWithPath: from + "/new/sub/f"))
        try Data("2".utf8).write(to: URL(fileURLWithPath: from + "/old"))
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: from + "/old")
        try Data("mine".utf8).write(to: URL(fileURLWithPath: to + "/old"))
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: from + "/new")

        try DirectoryMerge(from: from, into: to).run()
        #expect(files.contents(atPath: to + "/new/sub/f") == Data("1".utf8))
        #expect(files.contents(atPath: to + "/old") == Data("2".utf8))
        #expect(try mode(URL(fileURLWithPath: to + "/old")) == 0o755)
        #expect(try mode(URL(fileURLWithPath: to + "/new")) == 0o555)
        #expect(try files.contentsOfDirectory(atPath: to).sorted() == ["new", "old"])
    }

    @Test("A write-protected directory is refused before anything moves", .enabled(if: geteuid() != 0))
    func writeProtected() throws {
        try withTemporaryDirectory { directory in
            let files = FileManager.default
            let (from, to) = (directory.path + "/from", directory.path + "/to")
            for path in [from + "/a", from + "/sealed", to + "/a", to + "/sealed"] {
                try files.createDirectory(atPath: path, withIntermediateDirectories: true)
            }
            for path in [from + "/a/new", from + "/sealed/new"] {
                #expect(files.createFile(atPath: path, contents: nil))
            }
            try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: to + "/sealed")
            defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: to + "/sealed") }

            #expect(throws: CLIError.self) { try DirectoryMerge(from: from, into: to) }
            #expect(try files.contentsOfDirectory(atPath: to + "/a").isEmpty)

            // Nothing goes into it now, so it isn't in the way.
            try files.removeItem(atPath: from + "/sealed/new")
            try DirectoryMerge(from: from, into: to).run()
            #expect(files.fileExists(atPath: to + "/a/new"))
        }
    }

    @Test("A file follows a link that was named, and replaces one that only has its name")
    func fileOverLink() async throws {
        try await withServer { _, _ in
            FileServer.Answer(body: Data("new".utf8))
        } _: { copy, _, directory in
            let (mine, link) = (directory.appendingPathComponent("mine"), directory.appendingPathComponent("f"))
            try Data("old".utf8).write(to: mine)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: mine)
            _ = try await copy.download("/work/f", to: directory.path)
            #expect(try String(contentsOf: mine, encoding: .utf8) == "old")
            #expect(try String(contentsOf: link, encoding: .utf8) == "new")

            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: mine)
            _ = try await copy.download("/work/f", to: link.path)
            #expect(try String(contentsOf: mine, encoding: .utf8) == "new")
        }
    }

    @Test("A file goes up with its mode, and comes down into a directory without being writable by others")
    func fileRoundTrip() async throws {
        try await withServer(FileStore.answer) { copy, server, directory in
            let contents = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
            let source = directory.appendingPathComponent("tool & die")
            try contents.write(to: source)
            try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: source.path)

            let sent = try await copy.upload(source.path, to: "/work/a+b é")
            #expect(
                sent
                    == .init(
                        source: source.path, destination: "/work/a+b é", type: .file, sizeBytes: contents.count))
            #expect(
                server.requests.last?.head.uri
                    == "/base/api/sandboxes/\(Self.id)/files?path=/work/a%2Bb%20%C3%A9&mode=777")
            #expect(server.requests.last?.body == contents)

            let received = try await copy.download("/work/a+b é", to: directory.path)
            let file = directory.appendingPathComponent("a+b é")
            #expect(received.destination == directory.path + "/a+b é")
            #expect(try Data(contentsOf: file) == contents)
            #expect(try mode(file) == 0o755)
        }
    }

    @Test("A file never replaces a directory, and doesn't go deeper than asked")
    func fileOverDirectory() async throws {
        try await withServer { _, _ in
            FileServer.Answer(body: Data("new".utf8))
        } _: { copy, _, directory in
            let nested = directory.appendingPathComponent("f/f")
            try FileManager.default.createDirectory(
                at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("old".utf8).write(to: nested)
            for destination in [directory.path, directory.path + "/"] {
                await #expect(throws: CLIError.self) { try await copy.download("/work/f", to: destination) }
            }
            #expect(try String(contentsOf: nested, encoding: .utf8) == "old")
        }
    }

    @Test("Others can't read a private file while it is being written")
    func privateWhileWriting() async throws {
        try await withServer { _, _ in
            var answer = FileServer.Answer(body: Data(count: 64 << 20))
            answer.headers["X-File-Mode"] = "0600"
            return answer
        } _: { copy, _, directory in
            let watcher = Task.detached {
                var seen: Set<Int> = []
                while !Task.isCancelled {
                    for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
                        let attributes = try? FileManager.default.attributesOfItem(
                            atPath: directory.path + "/" + name)
                        if let mode = attributes?[.posixPermissions] as? NSNumber { seen.insert(mode.intValue) }
                    }
                    try? await Task.sleep(for: .milliseconds(1))
                }
                return seen
            }
            _ = try await copy.download("/work/key", to: directory.path + "/")
            watcher.cancel()
            #expect(await watcher.value.allSatisfy { $0 & 0o077 == 0 })
            #expect(try mode(directory.appendingPathComponent("key")) == 0o600)
        }
    }

    @Test("A download that breaks leaves the old file as it was", arguments: [true, false])
    func brokenDownload(hasLength: Bool) async throws {
        try await withServer { _, _ in
            FileServer.Answer(body: Data("half".utf8), missingBytes: hasLength ? 10 : nil, isCutOff: true)
        } _: { copy, _, directory in
            let file = directory.appendingPathComponent("file")
            try Data("old".utf8).write(to: file)
            await #expect(throws: CLIError.self) { try await copy.download("/file", to: file.path) }
            #expect(try Data(contentsOf: file) == Data("old".utf8))
            #expect(
                try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(".") } == [])
        }
    }

    @Test("A file without a length is refused where a cut would go unnoticed", arguments: [true, false])
    func unknownLength(noticesEveryCut: Bool) async throws {
        try await withServer(noticesEveryCut: noticesEveryCut) { _, _ in
            FileServer.Answer(body: Data("new".utf8), missingBytes: nil)
        } _: { copy, _, directory in
            let file = directory.appendingPathComponent("file")
            try Data("old".utf8).write(to: file)
            if noticesEveryCut {
                _ = try await copy.download("/file", to: file.path)
            } else {
                await #expect(throws: CLIError.self) { try await copy.download("/file", to: file.path) }
            }
            #expect(try Data(contentsOf: file) == Data((noticesEveryCut ? "new" : "old").utf8))
        }
    }

    @Test("An empty file arrives", arguments: [true, false])
    func emptyFile(noticesEveryCut: Bool) async throws {
        try await withServer(noticesEveryCut: noticesEveryCut) { _, _ in
            FileServer.Answer()
        } _: { copy, _, directory in
            let file = directory.appendingPathComponent("file")
            let received = try await copy.download("/file", to: file.path)
            #expect(received.sizeBytes == 0)
            #expect(try Data(contentsOf: file).isEmpty)
        }
    }

    /// Three files of two empty blocks each, which look like the end of an archive.
    private static let archive =
        ["a", "b", "c"].map { tarHeader($0, size: 1024) + Data(count: 1024) }.reduce(Data(), +) + Data(count: 1024)

    @Test(
        "A directory that was cut off changes nothing, wherever the cut is",
        arguments: [0, 100, 512, 1000, 1536, 3072, 4608, 5120])
    func cutOffDirectory(length: Int) async throws {
        // The answer itself ends properly, as it seems to on macOS.
        try await withServer { _, _ in
            FileServer.Answer(headers: ["Content-Type": "application/x-tar"], body: Self.archive.prefix(length))
        } _: { copy, _, directory in
            let (old, new) = (directory.appendingPathComponent("old"), directory.appendingPathComponent("new"))
            try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
            try Data("old".utf8).write(to: old.appendingPathComponent("a"))
            for destination in [old, new] {
                await #expect(throws: CLIError.self) { try await copy.download("/work", to: destination.path) }
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: old.path) == ["a"])
            #expect(try Data(contentsOf: old.appendingPathComponent("a")) == Data("old".utf8))
            #expect(!FileManager.default.fileExists(atPath: new.path))
        }
    }

    @Test("A whole directory of files that look like the end of an archive arrives")
    func directoryOfEmptyBlocks() async throws {
        try await withServer { _, _ in
            FileServer.Answer(headers: ["Content-Type": "application/x-tar"], body: Self.archive)
        } _: { copy, _, directory in
            let new = directory.appendingPathComponent("new")
            _ = try await copy.download("/work", to: new.path)
            #expect(try FileManager.default.contentsOfDirectory(atPath: new.path).sorted() == ["a", "b", "c"])
        }
    }

    @Test("Sizes in an archive are read in both of their forms")
    func archiveSizes() throws {
        try withTemporaryDirectory { (directory: URL) throws in
            let file = directory.appendingPathComponent("archive")
            func isComplete(_ archive: Data) throws -> Bool {
                try archive.write(to: file)
                return try TarArchive.isComplete(file)
            }
            let end = Data(count: 1024)
            var binary = Self.tarHeader("a", size: 0)
            binary.replaceSubrange(124..<136, with: [0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 1])
            #expect(try isComplete(end))
            #expect(try isComplete(Self.tarHeader("a", size: 513) + Data(repeating: 1, count: 1024) + end))
            #expect(try isComplete(binary + Data(repeating: 1, count: 1024) + end))
            #expect(try isComplete(binary + Data(repeating: 1, count: 1024)) == false)
            for nonsense in [[UInt8](repeating: 0xFF, count: 12), Array("not a number".utf8)] {
                binary.replaceSubrange(124..<136, with: nonsense)
                #expect(try isComplete(binary + end) == false)
            }
            binary.replaceSubrange(124..<136, with: [0x80, 0, 0, 0] + [UInt8](repeating: 0xFF, count: 8))
            #expect(try isComplete(binary + end) == false)
        }
    }

    @Test("Uploads replay all bytes after a retry, including empty files", arguments: [0, 130_000])
    func uploadRetry(size: Int) async throws {
        try await withServer { _, attempt in
            if attempt == 0 {
                return FileServer.Answer(status: .serviceUnavailable, headers: ["Retry-After": "0"])
            }
            return FileServer.Answer()
        } _: { copy, server, directory in
            let contents = Data(repeating: 42, count: size)
            let file = directory.appendingPathComponent("retry")
            try contents.write(to: file)
            _ = try await copy.upload(file.path, to: "/retry")
            #expect(server.requests.map(\.body) == [contents, contents])
        }
    }

    @Test("A sandbox that is waking up is asked again, and a token that has expired is replaced")
    func retries() async throws {
        try await withServer { _, attempt in
            switch attempt {
            case 0:
                FileServer.Answer(
                    status: .serviceUnavailable, headers: ["Retry-After": "0"],
                    body: Data(#"{"error":true,"reason":"waking up"}"#.utf8))
            case 1: FileServer.Answer(status: .unauthorized)
            // The answer to the refresh.
            case 2:
                FileServer.Answer(
                    headers: ["Content-Type": "application/json"],
                    body: Data(
                        #"{"access_token":"new","refresh_token":"r2","token_type":"Bearer","expires_in":3600}"#.utf8))
            default: FileServer.Answer(body: Data("contents".utf8))
            }
        } _: { copy, server, directory in
            let file = directory.appendingPathComponent("f")
            _ = try await copy.download("/f", to: file.path)
            #expect(try Data(contentsOf: file) == Data("contents".utf8))
            #expect(server.requests.count == 4)
            #expect(server.requests.last?.head.headers.first(name: "Authorization") == "Bearer new")
        }
    }

    @Test("What the server objects to is reported with its reason, and only once")
    func refusal() async throws {
        try await withServer { _, _ in
            FileServer.Answer(status: .conflict, body: Data(#"{"error":true,"reason":"/work: is a directory"}"#.utf8))
        } _: { copy, server, directory in
            let file = directory.appendingPathComponent("f")
            try Data("x".utf8).write(to: file)
            for action in [
                { _ = try await copy.upload(file.path, to: "/work") },
                { _ = try await copy.download("/work", to: file.path) },
            ] as [() async throws -> Void] {
                do {
                    try await action()
                    Issue.record("expected an error")
                } catch let error as CLIError {
                    #expect(error.description == "/work: is a directory (HTTP 409)")
                }
            }
            #expect(server.requests.count == 2)
            await #expect(throws: CLIError.self) { try await copy.upload(directory.path + "/nothing", to: "/work") }
            #expect(server.requests.count == 2)
        }
    }

    @Test("A refusal in the middle of a large upload is reported, not the connection that ends with it")
    func earlyRefusal() async throws {
        try await withServer { _, _ in
            FileServer.Answer(
                status: .insufficientStorage, body: Data(#"{"error":true,"reason":"disk full"}"#.utf8),
                isEarly: true)
        } _: { copy, _, directory in
            let file = directory.appendingPathComponent("large")
            try Data(count: 20_000_000).write(to: file)
            do {
                _ = try await copy.upload(file.path, to: "/work")
                Issue.record("expected an error")
            } catch let error as CLIError {
                #expect(error.description == "disk full (HTTP 507)")
            }
        }
    }

    // MARK: - Harness

    private func mode(_ file: URL) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    private static func tarHeader(_ name: String, size: Int) -> Data {
        var header = Data(count: 512)
        func put(_ text: String, at offset: Int) {
            header.replaceSubrange(offset..<(offset + text.utf8.count), with: Data(text.utf8))
        }
        put(name, at: 0)
        put("0000644", at: 100)
        let octal = String(size, radix: 8)
        put(String(repeating: "0", count: 11 - octal.count) + octal, at: 124)
        put("00000000000", at: 136)
        put("0", at: 156)
        put("ustar\u{0}00", at: 257)
        // The checksum counts itself as spaces.
        put("        ", at: 148)
        let sum = String(header.reduce(0) { $0 + Int($1) }, radix: 8)
        put(String(repeating: "0", count: 6 - sum.count) + sum + "\u{0}", at: 148)
        return header
    }

    private func withServer(
        noticesEveryCut: Bool = SandboxFileClient.sessionNoticesEveryCut,
        _ answer: @escaping FileServer.Handler,
        _ test: (SandboxCopy, FileServer, URL) async throws -> Void
    ) async throws {
        try await withTemporaryDirectoryAsync { directory in
            let server = try await FileServer.start(answer)
            let url = URL(string: "http://127.0.0.1:\(server.port)/base")!
            let store = CredentialStore(directory: directory.appendingPathComponent("config"))
            try store.store(
                StoredCredentials(accessToken: "old", refreshToken: "r1", expiresAt: nil), for: "test")
            let credentials = CredentialSession(
                contextName: "test", store: store,
                tokenEndpoint: { StratoClient.publicEndpoints(serverURL: url, signer: $0) })
            let work = directory.appendingPathComponent("work")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            do {
                try await test(
                    SandboxCopy(
                        client: SandboxFileClient(
                            serverURL: url, credentials: credentials, sandboxID: Self.id,
                            noticesEveryCut: noticesEveryCut)),
                    server, work)
            } catch {
                try? await server.stop()
                throw error
            }
            try await server.stop()
        }
    }
}

/// Keeps what is uploaded, as a sandbox would.
private enum FileStore {
    @Sendable static func answer(_ requests: [FileServer.Received], _ attempt: Int) -> FileServer.Answer {
        let request = requests[attempt]
        guard request.head.method == .GET else { return FileServer.Answer(body: Data("{}".utf8)) }
        let path = request.head.uri
        guard let upload = requests.last(where: { $0.head.method == .PUT && $0.head.uri.hasPrefix(path) }) else {
            return FileServer.Answer(status: .notFound)
        }
        return FileServer.Answer(
            headers: [
                "Content-Type": upload.head.headers.first(name: "Content-Type") ?? "", "X-File-Mode": "0777",
            ], body: upload.body)
    }
}

/// A plain HTTP server on the loopback interface.
private final class FileServer: Sendable {
    struct Received: Sendable {
        let head: HTTPRequestHead
        let body: Data
    }

    struct Answer: Sendable {
        var status: HTTPResponseStatus = .ok
        var headers: [String: String] = [:]
        var body = Data()
        /// Bytes that `Content-Length` promises on top of `body`. Without it a
        /// cut-off answer is chunked.
        var missingBytes: Int? = 0
        /// Closes the connection instead of ending the answer.
        var isCutOff = false
        /// Answers as soon as the request's body begins, and sends nothing more.
        var isEarly = false
    }

    /// Gets everything received so far and the index of the newest.
    typealias Handler = @Sendable ([Received], Int) -> Answer

    private let channel: any Channel
    private let received: Log
    private final class Log: Sendable {
        let requests = Mutex<[Received]>([])
    }

    var port: Int { channel.localAddress!.port! }
    var requests: [Received] { received.requests.withLock { $0 } }

    private init(channel: any Channel, received: Log) {
        self.channel = channel
        self.received = received
    }

    static func start(_ handler: @escaping Handler) async throws -> FileServer {
        let log = Log()
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    try channel.pipeline.syncOperations.addHandler(Connection(log: log, handler: handler))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        return FileServer(channel: channel, received: log)
    }

    func stop() async throws { try await channel.close() }

    private final class Connection: ChannelInboundHandler {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        private let log: Log
        private let handler: Handler
        private var head: HTTPRequestHead?
        private var body = Data()

        init(log: Log, handler: @escaping Handler) {
            self.log = log
            self.handler = handler
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let head):
                self.head = head
                body = Data()
            case .body(let buffer):
                body.append(contentsOf: buffer.readableBytesView)
                guard let head, body.count == buffer.readableBytes else { return }
                let early = handler([Received(head: head, body: body)], 0)
                if early.isEarly {
                    self.head = nil
                    respond(early, context: context)
                    // Goes on reading, as Vapor does. Closing with unread data
                    // resets the connection, which can discard the answer.
                    context.close(mode: .output, promise: nil)
                }
            case .end:
                guard let head else { return }
                let requests = log.requests.withLock { requests in
                    requests.append(Received(head: head, body: body))
                    return requests
                }
                respond(handler(requests, requests.count - 1), context: context)
            }
        }

        private func respond(_ answer: Answer, context: ChannelHandlerContext) {
            var head = HTTPResponseHead(version: .http1_1, status: answer.status)
            for (name, value) in answer.headers { head.headers.replaceOrAdd(name: name, value: value) }
            if let missing = answer.missingBytes {
                head.headers.replaceOrAdd(name: "Content-Length", value: String(answer.body.count + missing))
            }
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            context.writeAndFlush(
                wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: answer.body)))), promise: nil)
            if answer.isCutOff {
                context.close(promise: nil)
            } else {
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            }
        }
    }
}

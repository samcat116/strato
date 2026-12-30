import Foundation
import HTTPTypes

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Moves the contents of local files to and from a sandbox (STR-314).
///
/// The generated client buffers whole bodies in memory, which would not do for
/// files. These requests go from disk to the server and back instead.
public struct SandboxFileClient: Sendable {
    public struct Download: Sendable {
        /// A temporary file, which the caller moves or deletes.
        public let file: URL
        /// The file is a tar archive of a directory's contents.
        public let isArchive: Bool
        /// Permission bits of the file or directory in the sandbox.
        public let mode: Int
    }

    private let serverURL: URL
    private let credentials: CredentialSession
    private let sandboxID: String
    private let patience: Duration
    private let noticesEveryCut: Bool
    private let onWait: @Sendable (String) -> Void

    /// - Parameters:
    ///   - patience: How long to keep asking a sandbox that is starting or
    ///     waking up.
    ///   - noticesEveryCut: Whether `URLSession` fails when a download without a
    ///     length is cut off. If not, a file without one is refused.
    ///   - onWait: Called with the server's reason before the first wait.
    public init(
        serverURL: URL, credentials: CredentialSession, sandboxID: String, patience: Duration = .seconds(120),
        noticesEveryCut: Bool = Self.sessionNoticesEveryCut,
        onWait: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.serverURL = serverURL
        self.credentials = credentials
        self.sandboxID = sandboxID
        self.patience = patience
        self.noticesEveryCut = noticesEveryCut
        self.onWait = onWait
    }

    /// Apple's `URLSession` takes a chunked body that ends early for a complete
    /// one (#2172). The one on Linux reports it.
    public static var sessionNoticesEveryCut: Bool {
        #if canImport(FoundationNetworking)
        true
        #else
        false
        #endif
    }

    /// Stores `file` at `path`, or unpacks it there if it is a tar archive.
    public func upload(_ file: URL, isArchive: Bool, mode: Int? = nil, to path: String) async throws {
        var request = try request(.put, path: path, mode: mode)
        request.setValue(
            isArchive ? "application/x-tar" : "application/octet-stream", forHTTPHeaderField: "Content-Type")
        _ = try await send(request) { request, finish in
            try fileUploadTask(request, file: file) { data, response, error in
                finish(Result { try Self.received(data ?? Data(), response, error) })
            }
        }
    }

    /// An archive may still have been cut off: see ``TarArchive/isComplete(_:)``.
    public func download(_ path: String) async throws -> Download {
        let (file, response) = try await send(try request(.get, path: path)) { request, finish in
            URLSession.shared.downloadTask(with: request) { location, response, error in
                finish(
                    Result {
                        let (location, response) = try Self.received(location, response, error)
                        // The session deletes its file when this returns.
                        let kept = FileManager.default.temporaryDirectory
                            .appendingPathComponent("strato-\(UUID().uuidString)")
                        try FileManager.default.moveItem(at: location, to: kept)
                        return (kept, response)
                    })
            }
        } errorBody: { file in
            defer { try? FileManager.default.removeItem(at: file) }
            return (try? Data(contentsOf: file, options: .mappedIfSafe)) ?? Data()
        }
        let isArchive = response.value(forHTTPHeaderField: "Content-Type") == "application/x-tar"
        guard isArchive || noticesEveryCut || response.value(forHTTPHeaderField: "Content-Length") != nil else {
            try? FileManager.default.removeItem(at: file)
            throw CLIError.network(
                "The server didn't say how long '\(path)' is, so there is no telling whether all of it arrived. "
                    + "Try 'strato sandbox exec \(sandboxID) -- cat <path>' instead")
        }
        return Download(
            file: file,
            isArchive: isArchive,
            mode: response.value(forHTTPHeaderField: "X-File-Mode").flatMap { Int($0, radix: 8) } ?? 0o644)
    }

    // MARK: - Requests

    private func request(_ method: HTTPRequest.Method, path: String, mode: Int? = nil) throws -> URLRequest {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~/")
        guard let path = path.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw CLIError.config("The path in the sandbox is not valid text.")
        }
        var target = "/api/sandboxes/\(sandboxID)/files?path=\(path)"
        if let mode { target += "&mode=" + String(mode, radix: 8) }
        let url = try URLSessionClientTransport.url(
            baseURL: serverURL, request: HTTPRequest(method: method, scheme: nil, authority: nil, path: target))
        var request = URLRequest(url: url)
        request.httpMethod = method.rawValue
        // The server ends a transfer that stalls, and knows better when one has.
        request.timeoutInterval = 600
        return request
    }

    private func send(
        _ request: URLRequest,
        start:
            @Sendable (URLRequest, @escaping @Sendable (Result<(Data, HTTPURLResponse), any Error>) -> Void) throws ->
            URLSessionTask
    ) async throws -> (Data, HTTPURLResponse) {
        try await send(request, start: start, errorBody: { $0 })
    }

    /// Signs and sends `request`, again after a 401 if that can help, and
    /// again while the server asks to come back later.
    private func send<Body: Sendable>(
        _ request: URLRequest,
        start:
            @Sendable (URLRequest, @escaping @Sendable (Result<(Body, HTTPURLResponse), any Error>) -> Void) throws ->
            URLSessionTask,
        errorBody: (Body) -> Data
    ) async throws -> (Body, HTTPURLResponse) {
        let giveUp = ContinuousClock.now + patience
        var attempts = try await AuthorizationAttempts(session: credentials)
        var hasWaited = false
        while true {
            var signed = request
            try signed.authorize(with: attempts.current)
            let (body, response) = try await StartedTransfer.run { try start(signed, $0) }
            if (200..<300).contains(response.statusCode) { return (body, response) }

            let message = ErrorMappingMiddleware.message(from: errorBody(body))
            if try await attempts.shouldRepeat(
                status: response.statusCode, header: { response.value(forHTTPHeaderField: $0) })
            {
                continue
            }
            if [429, 503].contains(response.statusCode),
                let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init), seconds >= 0,
                ContinuousClock.now + .seconds(seconds) < giveUp
            {
                if !hasWaited { onWait(message) }
                hasWaited = true
                try await Task.sleep(for: .seconds(seconds))
                continue
            }
            throw CLIError.api(status: response.statusCode, message: message)
        }
    }

    private static func received<T>(_ body: T?, _ response: URLResponse?, _ error: (any Error)?) throws -> (
        T, HTTPURLResponse
    ) {
        if let error { throw CLIError.network(error.localizedDescription) }
        guard let body, let response = response as? HTTPURLResponse else {
            throw CLIError.network("The server's answer was empty")
        }
        return (body, response)
    }
}

/// Lets a cancelled task stop a transfer that may not have started yet.
final class StartedTransfer: @unchecked Sendable {
    static func run<T: Sendable>(
        _ start: (@escaping @Sendable (Result<T, any Error>) -> Void) throws -> URLSessionTask
    ) async throws -> T {
        let started = StartedTransfer()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                do {
                    let task = try start { continuation.resume(with: $0) }
                    task.resume()
                    started.set(task)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            started.cancel()
        }
    }

    private let lock = NSLock()
    private var task: URLSessionTask?
    private var isCancelled = false

    private func set(_ task: URLSessionTask) {
        lock.withLock {
            self.task = task
            if isCancelled { task.cancel() }
        }
    }

    private func cancel() {
        lock.withLock {
            isCancelled = true
            task?.cancel()
        }
    }
}

/// Build a fresh stream for each retry. FoundationNetworking's asynchronous file
/// reader can crash in curl_easy_pause when a server rejects an upload early.
func fileUploadTask(
    _ request: URLRequest, file: URL,
    completion: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void
) throws -> URLSessionTask {
    #if canImport(FoundationNetworking)
    guard let input = InputStream(url: file) else { throw CLIError.config("Cannot open upload file.") }
    var streamed = request
    // libcurl uses chunked transfer encoding for a body stream.
    streamed.setValue(nil, forHTTPHeaderField: "Content-Length")
    streamed.httpBodyStream = input
    return URLSession.shared.dataTask(with: streamed, completionHandler: completion)
    #else
    return URLSession.shared.uploadTask(with: request, fromFile: file, completionHandler: completion)
    #endif
}

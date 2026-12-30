import Foundation
import HTTPTypes
import OpenAPIRuntime

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A request to any path of the API, for `strato api`.
///
/// The generated client covers the operations this binary was built with. This
/// type sends what the caller wrote and hands back what the server answered.
public struct RawAPIRequest: Sendable {
    public enum Body: Sendable {
        case none
        case data(Data)
        case form([FormField])
    }

    public struct FormField: Sendable, Equatable {
        public enum Value: Sendable, Equatable {
            case text(String)
            case file(URL)
        }

        public let name: String
        public let value: Value

        /// Reads `name=value`, or `name=@path` for the contents of a file.
        public init(_ argument: String) throws {
            guard let equals = argument.firstIndex(of: "="), equals != argument.startIndex else {
                throw CLIError.config("Expected a form field as name=value or name=@file, not '\(argument)'.")
            }
            name = String(argument[..<equals])
            guard !name.contains(where: { $0.isNewline || $0 == "\"" || $0 == "\\" }) else {
                throw CLIError.config("Invalid form field name '\(name)'.")
            }
            let text = argument[argument.index(after: equals)...]
            value =
                text.hasPrefix("@") ? .file(URL(fileURLWithPath: String(text.dropFirst()))) : .text(String(text))
        }
    }

    let method: HTTPRequest.Method
    let path: String
    let headers: HTTPFields
    let body: Body

    /// - Parameters:
    ///   - method: Defaults to GET, or POST with a body.
    ///   - headers: Lines such as `Range: bytes=0-1023`.
    public init(method: String? = nil, path: String, headers: [String] = [], body: Body = .none) throws {
        // The login belongs to the context's server, so the caller can't name another one.
        guard path.hasPrefix("/"), !path.hasPrefix("//") else {
            throw CLIError.config("Give a path such as /api/projects. The server comes from the context.")
        }
        self.path = path

        var hasBody = true
        if case .none = body { hasBody = false }
        let name = method?.uppercased() ?? (hasBody ? "POST" : "GET")
        guard let parsed = HTTPRequest.Method(name) else { throw CLIError.config("Invalid method '\(name)'.") }
        self.method = parsed
        self.body = body

        var fields = HTTPFields()
        for line in headers {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let name = HTTPField.Name(String(parts[0])) else {
                throw CLIError.config("Expected a header as 'Name: value', not '\(line)'.")
            }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            guard name != .authorization else {
                throw CLIError.config("'strato api' signs the request with your login, so it can't take this header.")
            }
            guard HTTPField.isValidValue(value) else { throw CLIError.config("Invalid value for header '\(name)'.") }
            fields.append(HTTPField(name: name, value: value))
        }
        switch body {
        case .none: break
        case .data:
            if fields[.contentType] == nil { fields[.contentType] = "application/json" }
        case .form:
            guard fields[.contentType] == nil else {
                throw CLIError.config("A form sets its own Content-Type.")
            }
        }
        self.headers = fields
    }
}

/// The status and headers of an answer, whatever the status is.
public struct RawAPIResponse: Sendable {
    public let status: Int
    public let headers: [String: String]
    /// Why the login could not be renewed after this answer refused it.
    public fileprivate(set) var renewalFailure: (any Error)?

    public var isSuccess: Bool { (200..<300).contains(status) }

    /// The status and headers as text, ending with an empty line.
    public var head: String {
        let lines = headers.sorted { $0.key.lowercased() < $1.key.lowercased() }.map { "\($0.key): \($0.value)\n" }
        return "HTTP \(status)\n" + lines.joined() + "\n"
    }

    /// The reason the server gave for refusing the request.
    public func refusal(body: Data) -> any Error {
        renewalFailure ?? CLIError.api(status: status, message: ErrorMappingMiddleware.message(from: body))
    }
}

/// Sends `RawAPIRequest`s with the login of one context.
public struct RawAPIClient: Sendable {
    private let serverURL: URL
    private let credentials: CredentialSession

    public init(serverURL: URL, credentials: CredentialSession) {
        self.serverURL = serverURL
        self.credentials = credentials
    }

    /// Sends `request` and passes the answer on as it arrives. Redirects are
    /// answers too: following one could take the login to another server.
    public func send(
        _ request: RawAPIRequest,
        onResponse: @escaping @Sendable (RawAPIResponse) throws -> Void,
        onBody: @escaping @Sendable (Data) throws -> Void
    ) async throws -> RawAPIResponse {
        let target = HTTPRequest(method: request.method, scheme: nil, authority: nil, path: request.path)
        var message = URLRequest(url: try URLSessionClientTransport.url(baseURL: serverURL, request: target))
        message.httpMethod = request.method.rawValue
        message.timeoutInterval = 600
        for field in request.headers { message.addValue(field.value, forHTTPHeaderField: field.name.canonicalName) }

        switch request.body {
        case .none:
            return try await send(message, form: nil, onResponse: onResponse, onBody: onBody)
        case .data(let data):
            message.httpBody = data
            return try await send(message, form: nil, onResponse: onResponse, onBody: onBody)
        case .form(let fields):
            let boundary = "strato-\(UUID().uuidString)"
            message.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            // On disk, because a form can hold a disk image.
            return try await withStagedForm(fields, boundary: boundary) { form in
                try await send(message, form: form, onResponse: onResponse, onBody: onBody)
            }
        }
    }

    private func send(
        _ request: URLRequest, form: URL?,
        onResponse: @escaping @Sendable (RawAPIResponse) throws -> Void,
        onBody: @escaping @Sendable (Data) throws -> Void
    ) async throws -> RawAPIResponse {
        let token = try await credentials.accessToken()
        let first = RawTransfer(ignoring: 401, onResponse: onResponse, onBody: onBody)
        var response = try await first.run(Self.signed(request, with: token), form: form)
        guard response.status == 401 else { return response }

        let fresh: String
        do {
            fresh = try await credentials.refreshedAccessToken(replacing: token)
        } catch {
            try Task.checkCancellation()
            // Without a new login, the refusal is the answer.
            try onResponse(response)
            try onBody(first.ignoredBody)
            response.renewalFailure = error
            return response
        }
        let second = RawTransfer(ignoring: nil, onResponse: onResponse, onBody: onBody)
        return try await second.run(Self.signed(request, with: fresh), form: form)
    }

    /// The only place where this file touches the login.
    private static func signed(_ request: URLRequest, with token: String) -> URLRequest {
        var signed = request
        signed.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return signed
    }
}

/// One exchange. All delegate callbacks run on URLSession's serial queue.
private final class RawTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let ignoredStatus: Int?
    private let onResponse: @Sendable (RawAPIResponse) throws -> Void
    private let onBody: @Sendable (Data) throws -> Void
    private var response: RawAPIResponse?
    /// Complete once `run` has returned.
    private(set) var ignoredBody = Data()
    private var failure: (any Error)?
    private var completion: (@Sendable (Result<RawAPIResponse, any Error>) -> Void)?

    /// - Parameter ignoring: A status whose answer the caller retries, so
    ///   it is kept in `ignoredBody` instead of being passed on.
    init(
        ignoring: Int?, onResponse: @escaping @Sendable (RawAPIResponse) throws -> Void,
        onBody: @escaping @Sendable (Data) throws -> Void
    ) {
        ignoredStatus = ignoring
        self.onResponse = onResponse
        self.onBody = onBody
    }

    func run(_ request: URLRequest, form: URL?) async throws -> RawAPIResponse {
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await StartedTransfer.run { finish in
            completion = finish
            guard let form else { return session.dataTask(with: request) }
            #if canImport(FoundationNetworking)
            // See fileUploadTask: FoundationNetworking's own file reader can crash.
            guard let input = InputStream(url: form) else { throw CLIError.config("Cannot open upload file.") }
            var streamed = request
            streamed.httpBodyStream = input
            return session.dataTask(with: streamed)
            #else
            return session.uploadTask(with: request, fromFile: form)
            #endif
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard try started(dataTask).status != ignoredStatus else { return ignoredBody.append(data) }
            try onBody(data)
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        completion?(
            Result {
                if let failure { throw failure }
                if let error { throw CLIError.network(error.localizedDescription) }
                return try started(task)
            })
        completion = nil
    }

    /// Passes the status and headers on once, before the first byte of the body.
    private func started(_ task: URLSessionTask) throws -> RawAPIResponse {
        if let response { return response }
        guard let http = task.response as? HTTPURLResponse else { throw CLIError.network("Empty HTTP response.") }
        var headers: [String: String] = [:]
        for case let (name as String, value as String) in http.allHeaderFields { headers[name] = value }
        let received = RawAPIResponse(status: http.statusCode, headers: headers)
        response = received
        if received.status != ignoredStatus { try onResponse(received) }
        return received
    }
}

private func withStagedForm<Result: Sendable>(
    _ fields: [RawAPIRequest.FormField], boundary: String, send: (URL) async throws -> Result
) async throws -> Result {
    let staged = try stagingFile(in: FileManager.default.temporaryDirectory)
    defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
    let output = try FileHandle(forWritingTo: staged)
    defer { try? output.close() }
    for field in fields {
        var head = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field.name)\""
        switch field.value {
        case .text(let text):
            try output.write(contentsOf: Data("\(head)\r\n\r\n\(text)\r\n".utf8))
        case .file(let file):
            let body = try artifactFileBody(file)
            head += "; filename=\"\(file.lastPathComponent)\"\r\nContent-Type: application/octet-stream"
            try output.write(contentsOf: Data("\(head)\r\n\r\n".utf8))
            for try await chunk in body { try output.write(contentsOf: chunk) }
            try output.write(contentsOf: Data("\r\n".utf8))
        }
    }
    try output.write(contentsOf: Data("--\(boundary)--\r\n".utf8))
    try output.close()
    try Task.checkCancellation()
    return try await send(staged)
}

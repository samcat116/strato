import Foundation
import HTTPTypes
import OpenAPIRuntime
import StratoAPIClient
import Synchronization

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public func downloadSnapshotArtifact(
    serverURL: URL, credentials: CredentialSession, sandboxID: String, snapshotID: String,
    kind: Components.Schemas.SandboxSnapshotArtifactKind, to destination: URL
) async throws {
    try await download(serverURL: serverURL, credentials: credentials, destination: destination) { client in
        _ = try await client.downloadSnapshotArtifact(
            path: .init(sandboxID: sandboxID, snapshotID: snapshotID, artifactKind: kind)
        ).ok.body.binary
    }
}

public func downloadImageArtifact(
    serverURL: URL, credentials: CredentialSession, projectID: String, imageID: String,
    kind: Components.Schemas.ArtifactKind, to destination: URL
) async throws {
    try await download(serverURL: serverURL, credentials: credentials, destination: destination) { client in
        _ = try await client.downloadImage(
            path: .init(projectID: projectID, imageID: imageID), query: .init(artifact: kind)
        ).ok.body.binary
    }
}

private func download(
    serverURL: URL, credentials: CredentialSession, destination: URL,
    perform: (StratoAPIClient.Client) async throws -> Void
) async throws {
    let files = FileManager.default
    guard !files.fileExists(atPath: destination.path) else {
        throw CLIError.config("Destination already exists: \(destination.path)")
    }
    // Publish only after the transfer and generated response validation both succeed.
    let staging = try stagingFile(in: destination.deletingLastPathComponent())
    defer { try? files.removeItem(at: staging.deletingLastPathComponent()) }
    let client = StratoAPIClient.Client(
        serverURL: serverURL, transport: ArtifactTransport(credentials: credentials, download: staging))
    try await perform(client)
    try Task.checkCancellation()
    try files.moveItem(at: staging, to: destination)
}

public func uploadImageArtifact(
    serverURL: URL, credentials: CredentialSession, projectID: String, imageID: String,
    kind: Components.Schemas.ArtifactKind, file: URL
) async throws -> Components.Schemas.Image {
    let client = StratoAPIClient.Client(
        serverURL: serverURL, transport: ArtifactTransport(credentials: credentials, download: nil))
    let body = try artifactFileBody(file)
    return try await client.uploadImageArtifact(
        path: .init(projectID: projectID, imageID: imageID), query: .init(kind: kind),
        body: .multipartForm([.file(.init(payload: .init(body: body), filename: file.lastPathComponent))])
    ).ok.body.json
}

public func uploadNewImage(
    serverURL: URL, credentials: CredentialSession, projectID: String,
    request: Components.Schemas.CreateImageRequest, format: Components.Schemas.ImageFormat?, file: URL
) async throws -> Components.Schemas.Image {
    let client = StratoAPIClient.Client(
        serverURL: serverURL, transport: ArtifactTransport(credentials: credentials, download: nil))
    var parts: [Components.Schemas.ImageUploadForm] = [.name(.init(payload: .init(body: HTTPBody(request.name))))]
    if let value = request.description { parts.append(.description(.init(payload: .init(body: HTTPBody(value))))) }
    // A form field holds text, so the maps travel as JSON.
    if let value = request.labels {
        parts.append(
            .labels(.init(payload: .init(body: HTTPBody(try JSONEncoder().encode(value.additionalProperties))))))
    }
    if let value = request.annotations {
        parts.append(
            .annotations(.init(payload: .init(body: HTTPBody(try JSONEncoder().encode(value.additionalProperties))))))
    }
    if let value = request.architecture {
        parts.append(.architecture(.init(payload: .init(body: HTTPBody(value.rawValue)))))
    }
    if let format { parts.append(.format(.init(payload: .init(body: HTTPBody(format.rawValue))))) }
    if let value = request.defaultCpu {
        parts.append(.defaultCpu(.init(payload: .init(body: HTTPBody(String(value))))))
    }
    if let value = request.defaultMemory {
        parts.append(.defaultMemory(.init(payload: .init(body: HTTPBody(String(value))))))
    }
    if let value = request.defaultDisk {
        parts.append(.defaultDisk(.init(payload: .init(body: HTTPBody(String(value))))))
    }
    if let value = request.defaultCmdline {
        parts.append(.defaultCmdline(.init(payload: .init(body: HTTPBody(value)))))
    }
    parts.append(.file(.init(payload: .init(body: try artifactFileBody(file)), filename: file.lastPathComponent)))
    return try await client.createImage(
        path: .init(projectID: projectID), body: .multipartForm(.init(parts))
    ).ok.body.json
}

func artifactFileBody(_ file: URL) throws -> HTTPBody {
    guard !file.lastPathComponent.contains(where: { $0.isNewline || $0 == "\"" || $0 == "\\" }) else {
        throw CLIError.config("Invalid upload filename.")
    }
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
    let values = try file.resourceValues(forKeys: keys)
    guard values.isRegularFile == true, let size = values.fileSize, size <= 4 * 1024 * 1024 * 1024 else {
        throw CLIError.config("Choose a regular file no larger than 4 GiB.")
    }
    let input = try FileHandle(forReadingFrom: file)
    // A part's advertised Content-Length is only metadata. Reading until EOF
    // would let a truncated kernel replace the previous artifact on the server.
    let remaining = Mutex(size)
    let changed = CLIError.config("Upload source changed while staging: \(file.path). Retry with a stable file.")
    let modified = values.contentModificationDate
    let stream = AsyncThrowingStream<HTTPBody.ByteChunk, any Error>(unfolding: {
        try Task.checkCancellation()
        let chunk = try input.read(upToCount: 1024 * 1024) ?? Data()
        let left = remaining.withLock { count in
            count -= chunk.count
            return count
        }
        guard left >= 0 else { throw changed }
        if chunk.isEmpty {
            guard left == 0 else { throw changed }
            // Re-read the metadata without reusing URL's cached values.
            let current = try URL(fileURLWithPath: file.path).resourceValues(forKeys: keys)
            guard current.fileSize == size, current.contentModificationDate == modified else { throw changed }
            return nil
        }
        return .init(chunk)
    })
    return HTTPBody(stream, length: .known(Int64(size)))
}

/// Complete staging before starting any request, including token refresh.
func withStagedUpload<Result>(
    _ body: HTTPBody, in directory: URL = FileManager.default.temporaryDirectory,
    send: (URL) async throws -> Result
) async throws -> Result {
    let upload = try stagingFile(in: directory)
    defer { try? FileManager.default.removeItem(at: upload.deletingLastPathComponent()) }
    let output = try FileHandle(forWritingTo: upload)
    do {
        for try await chunk in body {
            try Task.checkCancellation()
            try output.write(contentsOf: chunk)
        }
        try output.close()
    } catch {
        try? output.close()
        throw error
    }
    try Task.checkCancellation()
    return try await send(upload)
}

private func stagingFile(in parent: URL) throws -> URL {
    let dir = parent.appendingPathComponent(".strato-\(UUID().uuidString)", isDirectory: true)
    let files = FileManager.default
    try files.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let file = dir.appendingPathComponent("artifact")
    guard files.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
        try? files.removeItem(at: dir)
        throw CLIError.config("Cannot create a temporary file in \(parent.path).")
    }
    return file
}

/// The normal middleware buffers requests for replay. Keep multipart payloads on
/// disk instead, retaining the generated routes, encoding and response validation.
private struct ArtifactTransport: ClientTransport {
    let credentials: CredentialSession
    let download: URL?

    func send(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var req = URLRequest(url: try URLSessionClientTransport.url(baseURL: baseURL, request: request))
        req.httpMethod = request.method.rawValue
        req.timeoutInterval = 600
        for field in request.headerFields {
            req.addValue(field.value, forHTTPHeaderField: field.name.canonicalName)
        }
        if let body {
            return try await withStagedUpload(body) { upload in
                try await transfer(req, upload: upload)
            }
        }
        return try await transfer(req, upload: nil)
    }

    private func transfer(_ request: URLRequest, upload: URL?) async throws -> (HTTPResponse, HTTPBody?) {
        var req = request
        var token = try await credentials.accessToken()
        var refreshed = false
        while true {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response): (Data, URLResponse)
            if let upload {
                (data, response) = try await StartedTransfer.run { finish in
                    try fileUploadTask(req, file: upload) { data, response, error in
                        finish(
                            Result {
                                if let error { throw CLIError.network(error.localizedDescription) }
                                guard let response else { throw CLIError.network("Empty HTTP response.") }
                                return (data ?? Data(), response)
                            })
                    }
                }
            } else if let download {
                (data, response) = try await DownloadWriter(file: download).run(req)
            } else {
                throw CLIError.config("Missing transfer file.")
            }
            guard let http = response as? HTTPURLResponse else { throw CLIError.network("Expected HTTP response.") }
            if http.statusCode == 401 && !refreshed {
                token = try await credentials.refreshedAccessToken(replacing: token)
                refreshed = true
                continue
            }
            guard http.statusCode == 200 else {
                throw CLIError.api(status: http.statusCode, message: ErrorMappingMiddleware.message(from: data))
            }
            var headers = HTTPFields()
            headers[.contentType] = http.value(forHTTPHeaderField: "Content-Type")
            return (HTTPResponse(status: .ok, headerFields: headers), HTTPBody(data))
        }
    }
}

/// Write successful responses directly to a private file. In particular, never
/// stage guest memory in FoundationNetworking's shared download directory.
/// All delegate callbacks run on URLSession's serial delegate queue.
private final class DownloadWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let file: FileHandle
    private var failure: (any Error)?
    private var errorBody = Data()
    private var completion: (@Sendable (Result<(Data, URLResponse), any Error>) -> Void)?

    init(file: URL) throws {
        self.file = try FileHandle(forWritingTo: file)
    }

    func run(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await StartedTransfer.run { finish in
            completion = finish
            return session.dataTask(with: request)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if (dataTask.response as? HTTPURLResponse)?.statusCode == 200 {
            do { try file.write(contentsOf: data) } catch {
                failure = CLIError.config("Unable to write the downloaded artifact: \(error.localizedDescription)")
                dataTask.cancel()
            }
        } else {
            errorBody.append(data.prefix(65536 - errorBody.count))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        completion?(
            Result {
                try file.close()
                if let error = failure ?? error { throw error }
                guard let response = task.response else { throw CLIError.network("Empty HTTP response.") }
                return (errorBody, response)
            })
        completion = nil
    }
}

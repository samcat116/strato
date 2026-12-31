import AsyncHTTPClient
import Crypto
import Testing
import Vapor
import Fluent
import VaporTesting
import NIOCore
import NIOHTTP1
import StratoShared
import AppTestSupport
import SQLKit
@testable import App

@Suite("Image Controller Tests", .serialized, .postgresFixture)
final class ImageControllerTests {

    // MARK: - Test Data Helpers

    /// Creates a ByteBuffer with QCOW2 magic bytes
    static func createQCOW2Buffer(size: Int = 1024) -> ByteBuffer {
        var buffer = ByteBufferAllocator().buffer(capacity: max(size, 72))

        // Magic: QFI\xFB (0x514649FB)
        buffer.writeBytes([0x51, 0x46, 0x49, 0xFB])

        // Version 3 (big-endian)
        buffer.writeInteger(UInt32(3), endianness: .big)

        // Backing file offset
        buffer.writeInteger(UInt64(0), endianness: .big)

        // Backing file size
        buffer.writeInteger(UInt32(0), endianness: .big)

        // Cluster bits
        buffer.writeInteger(UInt32(9), endianness: .big)

        // Virtual size (10GB)
        buffer.writeInteger(UInt64(10 * 1024 * 1024 * 1024), endianness: .big)

        buffer.writeRepeatingByte(0, count: 68)
        buffer.writeInteger(UInt32(104), endianness: .big)

        // Complete the first cluster and leave an end-of-extensions marker.
        let remaining = max(0, max(size, 512) - buffer.writerIndex)
        if remaining > 0 {
            buffer.writeRepeatingByte(0, count: remaining)
        }

        return buffer
    }

    /// Creates a ByteBuffer with raw (non-QCOW2) data
    static func createRawBuffer(size: Int = 1024) -> ByteBuffer {
        var buffer = ByteBufferAllocator().buffer(capacity: size)
        buffer.writeRepeatingByte(0x00, count: size)
        return buffer
    }

    static let qcow2VirtualSize = Int64(10 * 1024 * 1024 * 1024)

    /// One part of a multipart body: a form field, or a file when it has a name.
    struct Part {
        let name: String
        var filename: String?
        let content: ByteBuffer

        static func field(_ name: String, _ value: String) -> Part {
            Part(name: name, content: ByteBuffer(string: value))
        }

        static func file(_ filename: String, _ content: ByteBuffer) -> Part {
            Part(name: "file", filename: filename, content: content)
        }
    }

    /// A project whose images live in a temporary directory and whose URL
    /// imports are recorded instead of fetched.
    struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let user: User
        let organization: Organization
        let project: Project
        let projectID: UUID
        let token: String
        let storagePath: String

        var images: String { "/api/projects/\(projectID)/images" }

        /// Sends a request as the project's admin unless told otherwise.
        func send(
            _ method: HTTPMethod, _ path: String, token: String? = nil,
            _ encode: (inout TestingHTTPRequest) throws -> Void = { _ in }
        ) async throws -> TestingHTTPResponse {
            try await app.sendRequest(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token ?? self.token)
                try encode(&req)
            }
        }

        func upload(_ parts: [Part], to path: String? = nil) async throws -> TestingHTTPResponse {
            try await send(.POST, path ?? images) { ImageControllerTests.encodeMultipart(parts, into: &$0) }
        }

        func uploadArtifact(
            _ kind: String, _ filename: String, _ content: ByteBuffer, to imageID: UUID
        ) async throws -> ImageResponse {
            let response = try await upload(
                [.field("kind", kind), .file(filename, content)], to: "\(images)/\(imageID)/artifacts")
            #expect(response.status == .ok, "\(kind) \(filename)")
            return try response.content.decode(ImageResponse.self)
        }

        /// Creates an image with no artifacts and returns its ID.
        func createEmptyImage(name: String = "FC Image") async throws -> UUID {
            let response = try await send(.POST, images) { req in
                try req.content.encode(CreateImageRequest(name: name, architecture: .x86_64))
            }
            #expect(response.status == .ok)
            return try #require(try response.content.decode(ImageResponse.self).id)
        }

        func artifact(_ kind: ArtifactKind, of imageID: UUID) async throws -> ImageArtifact {
            try #require(
                try await ImageArtifact.query(on: app.db)
                    .filter(\.$image.$id == imageID)
                    .filter(\.$kind == kind)
                    .first())
        }

        /// The files in the store. Empty directories don't count: `delete(key:)`
        /// removes the object, not its parents.
        func storedFiles() -> [String] {
            let paths = (try? FileManager.default.subpathsOfDirectory(atPath: storagePath)) ?? []
            return paths.filter { path in
                var isDirectory: ObjCBool = false
                let exists = FileManager.default.fileExists(
                    atPath: "\(storagePath)/\(path)", isDirectory: &isDirectory)
                return exists && !isDirectory.boolValue
            }
        }
    }

    static func encodeMultipart(_ parts: [Part], into req: inout TestingHTTPRequest) {
        let boundary = "----TestBoundary\(UUID().uuidString)"
        var body = ByteBuffer()
        for part in parts {
            body.writeString("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(part.name)\"")
            if let filename = part.filename {
                body.writeString("; filename=\"\(filename)\"\r\nContent-Type: application/octet-stream")
            }
            body.writeString("\r\n\r\n")
            body.writeImmutableBuffer(part.content)
            body.writeString("\r\n")
        }
        body.writeString("--\(boundary)--\r\n")
        req.headers.contentType = HTTPMediaType(
            type: "multipart", subType: "form-data", parameters: ["boundary": boundary])
        req.body = body
    }

    func withImageFixture(_ test: (Fixture) async throws -> Void) async throws {
        let storagePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("strato-test-images-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: storagePath, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: storagePath) }

        try await withProjectApp(prefix: "image") { app, builder, project in
            // Installed on the app: changing the process environment would race
            // other suites that read it.
            app.imageObjectStore = FilesystemImageObjectStore(rootPath: storagePath)
            app.imageFetchService = MockImageFetchService()
            try await test(
                Fixture(
                    app: app, builder: builder, user: project.user, organization: project.organization,
                    project: project.project, projectID: try project.project.requireID(),
                    token: project.token, storagePath: storagePath))
        }
    }

    // MARK: - Authorization

    /// Every handler checks permission itself after the caller is authenticated,
    /// so each route is refused separately. A user with no binding must get 403,
    /// not an image or a change to one (issue #196).
    @Test("Every image route refuses a caller who is not signed in, and one with no access")
    func routesRefuseCallersWithoutAccess() async throws {
        try await withImageFixture { f in
            let image = try await f.builder.createImage(name: "Kept", project: f.project, uploadedBy: f.user)
            let path = "\(f.images)/\(try image.requireID())"
            let outsider = try await f.builder.createUser(
                username: "image-outsider", email: "image-outsider@example.com")
            let outsiderToken = try await outsider.generateAPIKey(on: f.app.db)

            typealias Route = (HTTPMethod, String, (inout TestingHTTPRequest) throws -> Void)
            let routes: [Route] = [
                (.GET, f.images, { _ in }),
                (.GET, path, { _ in }),
                (.GET, "\(path)/status", { _ in }),
                (.GET, "\(path)/download?artifact=disk-image", { _ in }),
                (
                    .POST, f.images,
                    {
                        try $0.content.encode(
                            CreateImageRequest(name: "URL Image", sourceURL: "https://example.com/image.qcow2"))
                    }
                ),
                (
                    .POST, f.images,
                    {
                        Self.encodeMultipart(
                            [.field("name", "Uploaded"), .file("test.qcow2", Self.createQCOW2Buffer())], into: &$0)
                    }
                ),
                (.PUT, path, { try $0.content.encode(UpdateImageRequest(name: "Renamed")) }),
                (.DELETE, path, { _ in }),
                (
                    .POST, "\(path)/artifacts",
                    {
                        Self.encodeMultipart(
                            [.field("kind", "kernel"), .file("vmlinux", Self.createRawBuffer())], into: &$0)
                    }
                ),
                (
                    .POST, "\(path)/artifacts/fetch",
                    {
                        try $0.content.encode(
                            ArtifactFetchRequest(kind: "kernel", sourceURL: "https://example.com/vmlinux"))
                    }
                ),
                (.DELETE, "\(path)/artifacts/disk-image", { _ in }),
            ]
            for (index, (method, url, encode)) in routes.enumerated() {
                let signedOut = try await f.app.sendRequest(method, url) { try encode(&$0) }
                #expect(signedOut.status == .unauthorized, "route \(index): \(method) \(url)")
                let refused = try await f.send(method, url, token: outsiderToken, encode)
                #expect(refused.status == .forbidden, "route \(index): \(method) \(url)")
            }

            #expect(try await Image.query(on: f.app.db).all().map(\.name) == ["Kept"])
            #expect(try await ImageArtifact.query(on: f.app.db).all().map(\.kind) == [.diskImage])
            #expect(f.storedFiles().isEmpty)
        }
    }

    @Test("An unknown image, one of another project, and an unknown project answer 404")
    func missingImagesAreNotFound() async throws {
        try await withImageFixture { f in
            let otherProject = try await f.builder.createProject(
                name: "Other Project", description: "Other project", organization: f.organization)
            let otherImage = try await f.builder.createImage(
                name: "Other Image", project: otherProject, uploadedBy: f.user)

            for imageID in [UUID(), try otherImage.requireID()] {
                let path = "\(f.images)/\(imageID)"
                for url in [path, "\(path)/status", "\(path)/download?artifact=disk-image"] {
                    #expect(try await f.send(.GET, url).status == .notFound, "GET \(url)")
                }
                let update = try await f.send(.PUT, path) { req in
                    try req.content.encode(UpdateImageRequest(name: "Updated"))
                }
                #expect(update.status == .notFound)
                #expect(try await f.send(.DELETE, path).status == .notFound)
            }
            #expect(try await Image.query(on: f.app.db).all().map(\.name) == ["Other Image"])
            #expect(try await f.send(.GET, "/api/projects/\(UUID())/images").status == .notFound)
        }
    }

    // MARK: - Read

    @Test("Images are listed, read and polled for their status")
    func readsImages() async throws {
        try await withImageFixture { f in
            let empty = try await f.send(.GET, f.images)
            #expect(empty.status == .ok)
            #expect(try empty.content.decode(PagedResponse<ImageResponse>.self).items.isEmpty)

            let ready = try await f.builder.createImage(
                name: "Detail Test Image", description: "Image description", project: f.project,
                filename: "detail.qcow2", uploadedBy: f.user)
            let listed = try await f.send(.GET, f.images).content.decode(PagedResponse<ImageResponse>.self).items
            #expect(listed.map(\.id) == [ready.id])
            #expect(listed.map(\.name) == ["Detail Test Image"])

            let read = try await f.send(.GET, "\(f.images)/\(try ready.requireID())")
            #expect(read.status == .ok)
            let image = try read.content.decode(ImageResponse.self)
            #expect(image.id == ready.id)
            #expect(image.name == "Detail Test Image")
            #expect(image.description == "Image description")
            #expect(image.filename == "detail.qcow2")

            let pending = try await f.builder.createImage(
                name: "Pending", project: f.project, status: .pending, uploadedBy: f.user,
                sourceURL: "https://example.com/image.qcow2")
            for (image, expected) in [(ready, ImageStatus.ready), (pending, .pending)] {
                let response = try await f.send(.GET, "\(f.images)/\(try image.requireID())/status")
                #expect(response.status == .ok)
                let status = try response.content.decode(ImageStatusResponse.self)
                #expect(status.id == image.id)
                #expect(status.status == expected)
            }
        }
    }

    @Test("A download needs a known artifact kind and a ready image")
    func downloadRefusals() async throws {
        try await withImageFixture { f in
            let ready = try await f.builder.createImage(name: "Ready", project: f.project, uploadedBy: f.user)
            let pending = try await f.builder.createImage(
                name: "Pending", project: f.project, status: .pending, uploadedBy: f.user)
            for path in [
                "\(try ready.requireID())/download",
                "\(try ready.requireID())/download?artifact=bogus",
                "\(try pending.requireID())/download?artifact=disk-image",
            ] {
                #expect(try await f.send(.GET, "\(f.images)/\(path)").status == .badRequest, "\(path)")
            }
        }
    }

    // MARK: - Create from JSON

    @Test("Creating from a URL leaves a pending image that knows its expected digest")
    func createFromURL() async throws {
        try await withImageFixture { f in
            // Uppercase on the way in: it is normalised so the compare after the
            // download can be a plain equality check.
            let digest = String(repeating: "AB", count: 32)
            for checksum in [digest, nil] {
                let response = try await f.send(.POST, f.images) { req in
                    try req.content.encode(
                        CreateImageRequest(
                            name: checksum == nil ? "No digest" : "With digest",
                            description: "Image from URL",
                            sourceURL: "https://example.com/image.qcow2",
                            checksum: checksum,
                            defaultCpu: 2,
                            defaultMemory: 4 * 1024 * 1024 * 1024,
                            defaultDisk: 20 * 1024 * 1024 * 1024))
                }
                #expect(response.status == .ok)
                let image = try response.content.decode(ImageResponse.self)
                #expect(image.name == (checksum == nil ? "No digest" : "With digest"))
                #expect(image.status == .pending)
                #expect(image.sourceURL == "https://example.com/image.qcow2")

                let artifact = try await f.artifact(.diskImage, of: try #require(image.id))
                #expect(artifact.expectedChecksum == checksum?.lowercased())
                // The observed digest stays empty until the download runs: the
                // caller's claim must never be mistaken for it.
                #expect(artifact.checksum.isEmpty)
            }
            #expect(try await grantsOnSingleResources(on: f.app.db) == [])
        }
    }

    /// A digest that could never match is a client error, not a download that
    /// runs to completion and then fails verification.
    @Test("Creating from a URL refuses a bad URL or a malformed checksum")
    func createFromURLRefusals() async throws {
        try await withImageFixture { f in
            let disk = "https://example.com/disk.qcow2"
            let cases: [(url: String, checksum: String?)] = [
                ("not-a-valid-url", nil),
                ("ftp://example.com/image.qcow2", nil),
                (disk, "deadbeef"),
                (disk, String(repeating: "a", count: 63)),
                (disk, String(repeating: "a", count: 65)),
                (disk, String(repeating: "z", count: 64)),  // right length, not hex
            ]
            for (url, checksum) in cases {
                let response = try await f.send(.POST, f.images) { req in
                    try req.content.encode(CreateImageRequest(name: "refused", sourceURL: url, checksum: checksum))
                }
                #expect(response.status == .badRequest, "\(url) \(checksum ?? "no checksum")")
            }
            #expect(try await Image.query(on: f.app.db).count() == 0)
        }
    }

    @Test("Chunked JSON image creation collects the whole document on the streaming upload route")
    func chunkedJSONCreate() async throws {
        try await withImageFixture { f in
            let app = f.app
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            do {
                let port = try #require(app.http.server.shared.localAddress?.port)
                var request = HTTPClientRequest(
                    url: "http://127.0.0.1:\(port)/api/projects/\(f.projectID)/images")
                request.method = .POST
                request.headers.bearerAuthorization = BearerAuthorization(token: f.token)
                request.headers.contentType = .json
                let chunks = AsyncStream<ByteBuffer> { continuation in
                    continuation.yield(ByteBuffer(string: #"{"name":"chunked","#))
                    continuation.yield(ByteBuffer(string: #""architecture":"arm64"}"#))
                    continuation.finish()
                }
                request.body = .stream(chunks, length: .unknown)
                let response = try await app.http.client.shared.execute(request, timeout: .seconds(20))
                let body = try await response.body.collect(upTo: 1 << 20)
                #expect(response.status == .ok)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let image = try decoder.decode(ImageResponse.self, from: Data(body.readableBytesView))
                #expect(image.name == "chunked")
                #expect(image.architecture == .arm64)
            } catch {
                await app.server.shutdown()
                throw error
            }
            await app.server.shutdown()
        }
    }

    @Test("What grants access to a source URL is kept, and left out of responses")
    func sourceURLSecrets() async throws {
        try await withImageFixture { f in
            let secret = "https://example.com:8443/a%20b/disk.qcow2?X-Amz-Signature=abc#part"
            let visible = "https://example.com:8443/a%20b/disk.qcow2"
            let created = try await f.send(.POST, f.images) { req in
                try req.content.encode(CreateImageRequest(name: "Presigned", sourceURL: secret))
            }
            #expect(created.status == .ok)
            let image = try created.content.decode(ImageResponse.self)
            #expect(image.sourceURL == visible)
            let read = try await f.send(.GET, "\(f.images)/\(try #require(image.id))")
            #expect(try read.content.decode(ImageResponse.self).artifacts.map(\.sourceURL) == [visible])
            // An import refuses user info, but a row from before that may have some.
            #expect(
                ImageArtifact.publicSourceURL("https://user:pass@example.com/disk.qcow2")
                    == "https://example.com/disk.qcow2")
            // The import still needs the whole URL.
            #expect(try await ImageArtifact.query(on: f.app.db).first()?.sourceURL == secret)
        }
    }

    @Test("Create image with no sourceURL creates an empty pending shell")
    func createEmptyShell() async throws {
        try await withImageFixture { f in
            let response = try await f.send(.POST, f.images) { req in
                try req.content.encode(
                    CreateImageRequest(
                        name: "Firecracker Shell", description: "Kernel + rootfs to follow", architecture: .arm64))
            }
            #expect(response.status == .ok)
            let image = try response.content.decode(ImageResponse.self)
            #expect(image.name == "Firecracker Shell")
            #expect(image.status == .pending)
            #expect(image.architecture == .arm64)
            #expect(image.artifacts.isEmpty)
            #expect(image.compatibleHypervisors.isEmpty)
            #expect(try await grantsOnSingleResources(on: f.app.db) == [])
        }
    }

    // MARK: - Create from an upload

    /// The upload path streams the multipart body into the object store instead
    /// of collecting it, so these pin the properties that used to fall out of
    /// buffering the whole body and hashing the finished file.

    @Test("Create image via multipart upload succeeds")
    func uploadImage() async throws {
        try await withImageFixture { f in
            let response = try await f.upload([
                .field("name", "Uploaded Image"), .field("description", "Test upload"),
                .file("test.qcow2", Self.createQCOW2Buffer()),
            ])
            #expect(response.status == .ok)
            let image = try response.content.decode(ImageResponse.self)
            #expect(image.name == "Uploaded Image")
            #expect(image.status == .ready)
            #expect(image.format == .qcow2)
            #expect(image.filename == "test.qcow2")
            #expect(image.checksum != nil)
            let artifact = try await f.artifact(.diskImage, of: try #require(image.id))
            #expect(artifact.virtualSize == Self.qcow2VirtualSize)
        }
    }

    @Test("Uploaded bytes land in the store byte-for-byte")
    func uploadStoresExactBytes() async throws {
        try await withImageFixture { f in
            // Larger than one parser chunk so the streaming path is exercised
            // across multiple `execute` calls rather than a single buffer.
            let content = String(repeating: "strato-image-payload-", count: 50_000)
            let response = try await f.upload([
                .field("name", "Streamed"), .file("disk.img", ByteBuffer(string: content)),
            ])
            #expect(response.status == .ok)
            let image = try response.content.decode(ImageResponse.self)
            #expect(image.size == Int64(content.utf8.count))
            // Independently computed SHA-256 of the multi-chunk payload above.
            #expect(image.checksum == "a77c7949331eb92bd363f39f845d24acf66de1fda46025308c75ca7cb6c1bfe4")

            let artifact = try await f.artifact(.diskImage, of: try #require(image.id))
            let stored = try String(contentsOfFile: "\(f.storagePath)/\(artifact.storagePath)", encoding: .utf8)
            #expect(stored == content)
        }
    }

    @Test("Form fields sent after the file part are still applied")
    func fieldsAfterFilePartAreApplied() async throws {
        // The frontend appends `file` first and metadata afterwards
        // (control-plane/web/src/lib/api/images.ts), so a streaming parser that
        // only read fields seen before the file would silently drop the name.
        try await withImageFixture { f in
            let response = try await f.upload([
                .file("disk.img", ByteBuffer(string: "payload")), .field("name", "Named After File"),
            ])
            #expect(response.status == .ok)
            #expect(try response.content.decode(ImageResponse.self).name == "Named After File")
        }
    }

    /// The regression behind the "raw .img stored as qcow2" report: an upload
    /// with no explicit format must be detected, never assumed. A headerless file
    /// could be raw, a fixed VHD or a flat VMDK, so a claim of those is taken on
    /// trust; qcow2 always carries its magic, so that claim is not.
    @Test("An upload's format is detected, and a claim is honoured only where the bytes allow it")
    func uploadFormatClaims() async throws {
        try await withImageFixture { f in
            let raw = Self.createRawBuffer()
            let qcow2 = Self.createQCOW2Buffer()
            let cases: [(name: String, filename: String, content: ByteBuffer, claim: String?, stored: ImageFormat?)] = [
                ("detected-raw", "disk.img", raw, nil, .raw),
                ("flat-vmdk", "disk.vmdk", raw, "vmdk", .vmdk),
                ("claims-qcow2-without-magic", "disk.img", raw, "qcow2", nil),
                ("claims-raw-for-qcow2", "disk.qcow2", qcow2, "raw", nil),
                ("claims-unknown-format", "disk.qcow2", qcow2, "wat", nil),
            ]
            for (name, filename, content, claim, stored) in cases {
                let claimed = claim.map { [Part.field("format", $0)] } ?? []
                let response = try await f.upload([Part.field("name", name)] + claimed + [Part.file(filename, content)])
                if let stored {
                    #expect(response.status == .ok, "\(name)")
                    #expect(try response.content.decode(ImageResponse.self).format == stored, "\(name)")
                } else {
                    #expect(response.status == .badRequest, "\(name)")
                }
            }
            #expect(try await grantsOnSingleResources(on: f.app.db) == [])
        }
    }

    /// By the time the fields are readable the temporary image row exists and the
    /// bytes may already be in the object store, so a refusal has to take both
    /// back out, or a 400 leaves a row pointing at bytes nobody will finish
    /// describing. The form is held to the same ceilings as the JSON body (STR-195).
    @Test("A refused upload leaves neither an image row nor stored bytes")
    func refusedUploadCleansUp() async throws {
        try await withImageFixture { f in
            let qcow2 = Self.createQCOW2Buffer()
            let fillers = (0...StreamingMultipartReceiver.maxFieldCount).map { Part.field("filler\($0)", "x") }
            let cases: [(name: String, parts: [Part])] = [
                (
                    "format contradicted by the header",
                    [.field("name", "Bad"), .field("format", "raw"), .file("disk.img", qcow2)]
                ),
                (
                    // The writer is opened under the first part's key, but the
                    // second would overwrite `filename`.
                    "a second file",
                    [
                        .field("name", "Two files"), .file("first.img", ByteBuffer(string: "first bytes")),
                        .file("second.img", ByteBuffer(string: "second bytes")),
                    ]
                ),
                (
                    // Each field is small, so only the count cap stops a client
                    // from growing the field dictionary without limit.
                    "too many fields",
                    fillers + [Part.file("disk.img", ByteBuffer(string: "bytes"))]
                ),
                (
                    "oversized name",
                    [
                        .field("name", String(repeating: "n", count: Validate.nameLength + 1)),
                        .file("oversized.qcow2", qcow2),
                    ]
                ),
                (
                    "oversized description",
                    [
                        .field("name", "fine-name"),
                        .field("description", String(repeating: "d", count: Validate.textLength + 1)),
                        .file("oversized-description.qcow2", qcow2),
                    ]
                ),
            ]
            for (name, parts) in cases {
                let refused = try await f.upload(parts)
                #expect(refused.status == .badRequest, "\(name)")
                #expect(try await Image.query(on: f.app.db).count() == 0, "\(name)")
                #expect(f.storedFiles().isEmpty, "\(name)")
            }

            let atLimit = String(repeating: "n", count: Validate.nameLength)
            #expect(try await f.upload([.field("name", atLimit), .file("at-limit.qcow2", qcow2)]).status == .ok)
            #expect(try await Image.query(on: f.app.db).all().map(\.name) == [atLimit])
        }
    }

    @Test("A database failure while the artifact is saved leaves no image, by URL or by upload")
    func artifactPersistenceFailureRollsBack() async throws {
        try await withImageFixture { f in
            // The fixture's database is disposable, so the trigger can stay.
            let sql = try #require(f.app.db as? any SQLDatabase)
            try await sql.raw(
                """
                CREATE FUNCTION fail_image_artifact_insert() RETURNS trigger AS $$
                BEGIN
                    RAISE EXCEPTION 'forced image artifact insert failure';
                END;
                $$ LANGUAGE plpgsql
                """
            ).run()
            try await sql.raw(
                """
                CREATE TRIGGER fail_image_artifact_insert
                BEFORE INSERT ON image_artifacts
                FOR EACH ROW EXECUTE FUNCTION fail_image_artifact_insert()
                """
            ).run()

            let imported = try await f.send(.POST, f.images) { req in
                try req.content.encode(
                    CreateImageRequest(name: "rolled-back", sourceURL: "https://example.com/disk.qcow2"))
            }
            #expect(imported.status == .internalServerError)
            #expect(try await Image.query(on: f.app.db).count() == 0)
            #expect(try await ImageArtifact.query(on: f.app.db).count() == 0)

            let uploaded = try await f.upload([
                .field("name", "rolled-back"), .file("failed.qcow2", Self.createQCOW2Buffer()),
            ])
            #expect(uploaded.status == .internalServerError)
            #expect(try await Image.query(on: f.app.db).count() == 0)
            #expect(f.storedFiles().isEmpty)

            #expect(
                try await RoleBinding.query(on: f.app.db)
                    .filter(\.$nodeType == IAMNodeType.image.rawValue)
                    .count() == 0)
        }
    }

    // MARK: - Update and delete

    @Test("An update changes the fields it names and no others")
    func updateImage() async throws {
        try await withImageFixture { f in
            let image = try await f.builder.createImage(
                name: "Original Name", description: "Original description", project: f.project, uploadedBy: f.user)
            let path = "\(f.images)/\(try image.requireID())"

            let full = try await f.send(.PUT, path) { req in
                try req.content.encode(
                    UpdateImageRequest(
                        name: "Updated Name",
                        description: "Updated description",
                        defaultCpu: 4,
                        defaultMemory: 8 * 1024 * 1024 * 1024,
                        defaultDisk: 50 * 1024 * 1024 * 1024,
                        defaultCmdline: "console=ttyS0"))
            }
            #expect(full.status == .ok)
            let updated = try full.content.decode(ImageResponse.self)
            #expect(updated.name == "Updated Name")
            #expect(updated.description == "Updated description")
            #expect(updated.defaultCpu == 4)

            let partial = try await f.send(.PUT, path) { req in
                try req.content.encode(UpdateImageRequest(name: "New Name Only"))
            }
            #expect(partial.status == .ok)
            let renamed = try partial.content.decode(ImageResponse.self)
            #expect(renamed.name == "New Name Only")
            #expect(renamed.description == "Updated description")
            #expect(renamed.defaultCpu == 4)
        }
    }

    @Test("Delete image removes its row, bytes and bindings")
    func deleteImage() async throws {
        try await withImageFixture { f in
            let image = try await f.builder.createImage(project: f.project, uploadedBy: f.user)
            let imageID = try image.requireID()

            let key = ImageObjectKey.artifact(
                projectId: f.projectID, imageId: imageID,
                kind: ArtifactKind.diskImage.protocolValue, objectId: UUID(), filename: "test.qcow2")
            let file = URL(fileURLWithPath: "\(f.storagePath)/\(key)")
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("test content".utf8).write(to: file)

            // A binding on the image, which the delete has
            // to drop with the row — bindings have no FK to it (STR-112).
            try await RoleBindingService.grant(
                principalType: .user, principalID: try f.user.requireID(), role: .admin,
                nodeType: .image, nodeID: imageID, createdBy: try f.user.requireID(), on: f.app.db)

            #expect(try await f.send(.DELETE, "\(f.images)/\(imageID)").status == .noContent)
            #expect(try await Image.find(imageID, on: f.app.db) == nil)

            // The bytes went with it, and the cleanup intent was settled.
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(try await ImageObjectDeletion.query(on: f.app.db).count() == 0)

            let bindings = try await RoleBinding.query(on: f.app.db)
                .filter(\.$nodeType == IAMNodeType.image.rawValue)
                .filter(\.$nodeID == imageID)
                .count()
            #expect(bindings == 0)
        }
    }

    // MARK: - Artifacts

    @Test("A kernel and a rootfs make an image Firecracker-ready until one is deleted")
    func firecrackerArtifacts() async throws {
        try await withImageFixture { f in
            let imageID = try await f.createEmptyImage()

            // Kernel alone is not bootable — image stays pending.
            let afterKernel = try await f.uploadArtifact("kernel", "vmlinux", Self.createRawBuffer(), to: imageID)
            #expect(afterKernel.status == .pending)
            #expect(afterKernel.compatibleHypervisors.isEmpty)
            #expect(afterKernel.artifacts.contains { $0.kind == .kernel })

            // Adding a rootfs completes the pair — image becomes ready.
            let afterRootfs = try await f.uploadArtifact(
                "rootfs", "rootfs.ext4", Self.createRawBuffer(), to: imageID)
            #expect(afterRootfs.status == .ready)
            #expect(afterRootfs.compatibleHypervisors.contains(.firecracker))
            #expect(afterRootfs.artifacts.count == 2)

            // The kernel artifact carries no disk format; the rootfs is raw.
            let kernel = try #require(afterRootfs.artifacts.first { $0.kind == .kernel })
            #expect(kernel.format == nil)
            let rootfs = try #require(afterRootfs.artifacts.first { $0.kind == .rootfs })
            #expect(rootfs.format == .raw)

            let deleted = try await f.send(.DELETE, "\(f.images)/\(imageID)/artifacts/rootfs")
            #expect(deleted.status == .ok)
            let reverted = try deleted.content.decode(ImageResponse.self)
            #expect(reverted.status == .pending)
            #expect(reverted.compatibleHypervisors.isEmpty)
            #expect(reverted.artifacts.map(\.kind) == [.kernel])
        }
    }

    /// The artifact path validates filenames through its own whitelist. When
    /// `ImageFormat` grew vmdk/vhd/vhdx only the upload one was widened, so an
    /// advertised format was refused before detection ever ran.
    @Test("Disk artifacts accept a vmdk filename, and a kernel stays opaque whatever its bytes")
    func artifactFilenamesAndFormats() async throws {
        try await withImageFixture { f in
            let imageID = try await f.createEmptyImage()
            _ = try await f.uploadArtifact("disk-image", "disk.vmdk", Self.createQCOW2Buffer(), to: imageID)
            _ = try await f.uploadArtifact("rootfs", "rootfs.vmdk", Self.createRawBuffer(), to: imageID)
            let image = try await f.uploadArtifact(
                "kernel", "vmlinux", ByteBuffer(bytes: ImageValidationService.qcow2Magic), to: imageID)

            #expect(image.artifacts.count == 3)
            #expect(image.artifacts.contains { $0.kind == .diskImage })
            #expect(image.artifacts.contains { $0.kind == .rootfs })
            let kernel = try #require(image.artifacts.first { $0.kind == .kernel })
            #expect(kernel.format == nil)
        }
    }

    @Test("Uploading an artifact again replaces it under a new key and collects the old bytes")
    func uploadArtifactReplacesExisting() async throws {
        // Replacing an artifact used to reuse the same key, so the old
        // object's delete had to be skipped or it would remove the new bytes.
        // Every upload now has its own key (STR-368): the new bytes are never
        // at risk, and the old object is collected.
        try await withImageFixture { f in
            let imageID = try await f.createEmptyImage()
            var keys: [String] = []
            for (filename, content) in [
                ("vmlinuz", "first kernel"), ("vmlinuz", "the second kernel"), ("vmlinux", "a third kernel"),
            ] {
                let image = try await f.uploadArtifact("kernel", filename, ByteBuffer(string: content), to: imageID)
                #expect(image.artifacts.map(\.kind) == [.kernel])
                #expect(image.artifacts.first?.filename == filename)

                let artifact = try await f.artifact(.kernel, of: imageID)
                #expect(artifact.size == Int64(content.utf8.count))
                let digest = SHA256.hash(data: Data(content.utf8))
                #expect(artifact.checksum == digest.map { String(format: "%02x", $0) }.joined())
                let stored = try String(
                    contentsOfFile: "\(f.storagePath)/\(artifact.storagePath)", encoding: .utf8)
                #expect(stored == content)
                #expect(f.storedFiles().count == 1)
                keys.append(artifact.storagePath)
            }
            #expect(Set(keys).count == 3)
            #expect(try await ImageObjectDeletion.query(on: f.app.db).count() == 0)
        }
    }

    @Test("An artifact's kind has to be known, and known before its file")
    func artifactKindPrecedesFile() async throws {
        // The object key embeds the kind, so it is needed before the first byte
        // is written: in the query, or in a field ahead of the file. This pins
        // the error other clients get, rather than a mis-keyed object.
        try await withImageFixture { f in
            let imageID = try await f.createEmptyImage()
            let path = "\(f.images)/\(imageID)/artifacts"
            let file = Part.file("vmlinuz", ByteBuffer(string: "kernel bytes"))

            #expect(try await f.upload([file, .field("kind", "kernel")], to: path).status == .badRequest)
            #expect(try await f.upload([.field("kind", "bogus"), file], to: path).status == .badRequest)
            #expect(try await ImageArtifact.query(on: f.app.db).count() == 0)

            #expect(try await f.upload([file], to: "\(path)?kind=kernel").status == .ok)
            let kernel = try await f.artifact(.kernel, of: imageID)
            #expect(kernel.storagePath.hasPrefix("\(f.projectID)/\(imageID)/kernel/"))
            #expect(kernel.storagePath.hasSuffix("/vmlinuz"))
            let stored = try String(contentsOfFile: "\(f.storagePath)/\(kernel.storagePath)", encoding: .utf8)
            #expect(stored == "kernel bytes")
        }
    }

    /// Each offset plants one way for a qcow2 file to name another file: a
    /// backing file, an external data file, and the header extension naming it.
    @Test("Both upload routes refuse a qcow2 file that refers to another file", arguments: [15, 79, 104])
    func rejectsExternalQcowMetadataOnBothUploadRoutes(offset: Int) async throws {
        try await withImageFixture { f in
            var bytes = Self.createQCOW2Buffer()
            bytes.setInteger(UInt8(4), at: offset)
            if offset == 104 { bytes.setInteger(UInt32(0x44415441), at: offset, endianness: .big) }
            let imageID = try await f.createEmptyImage()
            for route in [f.images, "\(f.images)/\(imageID)/artifacts?kind=disk-image"] {
                let response = try await f.upload(
                    [.field("name", "unsafe"), .file("unsafe.qcow2", bytes)], to: route)
                #expect(response.status == .badRequest, "\(route)")
            }
            #expect(try await ImageArtifact.query(on: f.app.db).count() == 0)
        }
    }

    @Test("A refused replacement leaves the published artifact as it was")
    func rejectedArtifactReplacementPreservesPublishedBytes() async throws {
        try await withImageFixture { f in
            let imageID = try await f.createEmptyImage()
            let original = Self.createQCOW2Buffer()
            let ready = try await f.uploadArtifact("disk-image", "same.qcow2", original, to: imageID)
            #expect(ready.status == .ready)
            let published = try await f.artifact(.diskImage, of: imageID)
            let file = URL(fileURLWithPath: "\(f.storagePath)/\(published.storagePath)")
            let oldBytes = try Data(contentsOf: file)

            var unsafe = original
            unsafe.setInteger(UInt64(1 << 2), at: 72, endianness: .big)
            let refused = try await f.upload(
                [.field("kind", "disk-image"), .file("same.qcow2", unsafe)],
                to: "\(f.images)/\(imageID)/artifacts")
            #expect(refused.status == .badRequest)

            #expect(try Data(contentsOf: file) == oldBytes)
            let artifact = try await f.artifact(.diskImage, of: imageID)
            #expect(artifact.status == .ready)
            #expect(artifact.checksum == ready.artifacts.first?.checksum)
        }
    }

    @Test("Fetching an artifact from a URL leaves it pending and refuses a URL that is not HTTP")
    func fetchArtifact() async throws {
        try await withImageFixture { f in
            let path = "\(f.images)/\(try await f.createEmptyImage())/artifacts/fetch"

            let refused = try await f.send(.POST, path) { req in
                try req.content.encode(ArtifactFetchRequest(kind: "rootfs", sourceURL: "ftp://example.com/rootfs"))
            }
            #expect(refused.status == .badRequest)

            let accepted = try await f.send(.POST, path) { req in
                try req.content.encode(
                    ArtifactFetchRequest(kind: "kernel", sourceURL: "https://example.com/vmlinux"))
            }
            #expect(accepted.status == .ok)
            // The pending kernel exists but does not make the image bootable.
            let image = try accepted.content.decode(ImageResponse.self)
            #expect(image.status == .pending)
            #expect(image.compatibleHypervisors.isEmpty)
            #expect(image.artifacts.count == 1)
            let kernel = try #require(image.artifacts.first { $0.kind == .kernel })
            #expect(kernel.status == .pending)
            #expect(kernel.sourceURL == "https://example.com/vmlinux")

            // The background fetch was scheduled for exactly one artifact.
            let mock = try #require(f.app.imageFetchService as? MockImageFetchService)
            #expect(await mock.startedArtifactFetches.count == 1)
        }
    }

    @Test("A pending URL artifact is not sent to agents by buildImageInfo")
    func pendingArtifactExcludedFromImageInfo() async throws {
        try await withImageFixture { f in
            // A ready Firecracker image (kernel + rootfs uploaded)...
            let imageID = try await f.createEmptyImage()
            _ = try await f.uploadArtifact("kernel", "vmlinux", Self.createRawBuffer(), to: imageID)
            let ready = try await f.uploadArtifact("rootfs", "rootfs.ext4", Self.createRawBuffer(), to: imageID)
            #expect(ready.status == .ready)

            // ...gains a still-pending disk-image via URL.
            let fetched = try await f.send(.POST, "\(f.images)/\(imageID)/artifacts/fetch") { req in
                try req.content.encode(
                    ArtifactFetchRequest(kind: "disk-image", sourceURL: "https://example.com/disk.qcow2"))
            }
            #expect(fetched.status == .ok)

            let image = try #require(try await Image.find(imageID, on: f.app.db))
            try await image.$artifacts.load(on: f.app.db)
            let info = try VMSpecBuilder.buildImageInfo(from: image)
            // Only the two ready artifacts are offered; the pending disk-image is withheld.
            #expect(info.artifacts.values.count == 2)
            #expect(!info.artifacts.values.contains { $0.kind == .diskImage })
        }
    }
}

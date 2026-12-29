import Foundation
import Vapor
import Fluent
import NIOCore
import StratoShared

struct ImageController: RouteCollection {
    /// Upper bound on a single multipart upload, enforced as bytes stream past
    /// so an over-large upload gets a 413 instead of filling the image store.
    /// Both handlers now stream into the store rather than buffering the body,
    /// so this no longer bounds control-plane memory — it bounds what one
    /// request may persist. Keep it in sync with the compose proxy's
    /// `client_max_body_size` and with `ImageFetchService.maxDownloadBytes`.
    static let maxUploadBytes: Int64 = 4 * 1024 * 1024 * 1024  // 4 GiB

    func boot(routes: any RoutesBuilder) throws {
        // Project-scoped image routes
        let projectImages = routes.grouped("api", "projects", ":projectID", "images")

        projectImages.get(use: index)
        projectImages.on(.POST, body: .stream, use: create)

        projectImages.group(":imageID") { image in
            image.get(use: show)
            image.put(use: update)
            image.delete(use: delete)
            image.get("download", use: download)
            image.get("status", use: status)

            // Typed-artifact management (kernel/rootfs/initramfs for Firecracker,
            // or replacing an image's disk-image).
            image.on(.POST, "artifacts", body: .stream, use: uploadArtifact)
            image.post("artifacts", "fetch", use: fetchArtifact)
            image.delete("artifacts", ":kind", use: deleteArtifact)
        }
    }

    // MARK: - List Images

    /// Query params: limit/offset (optional) — select the page.
    func index(req: Request) async throws -> PagedResponse<ImageResponse> {
        let paging = try ListPaging.decode(from: req)
        // Verify project exists and user has access
        let projectID = try await req.requireProject().requireID()

        // Check user permission on project (view_project permission allows listing images)
        let hasPermission = try await req.can("project:read", on: IAMNode(type: .project, id: projectID))

        guard hasPermission else {
            throw Abort(.forbidden, reason: "Access denied to project")
        }

        // Get all images for the project
        let images = try await Image.query(on: req.db)
            .filter(\.$project.$id == projectID)
            .filter(req.metadataFilters())
            .with(\.$artifacts)
            .sort(\.$createdAt, .descending)
            .sort(\.$id, .descending)
            .all()

        return paging.page(images.map { ImageResponse(from: $0) })
    }

    // MARK: - Get Image Details

    func show(req: Request) async throws -> ImageResponse {
        let projectID = try req.requireUUIDParameter("projectID", reason: "Invalid project or image ID")
        let imageID = try req.requireUUIDParameter("imageID", reason: "Invalid project or image ID")

        guard let image = try await Image.find(imageID, on: req.db) else {
            throw Abort(.notFound, reason: "Image not found")
        }
        // Load artifacts so the response carries compatibility metadata.
        try await image.$artifacts.load(on: req.db)

        // Verify image belongs to the project
        guard image.$project.id == projectID else {
            throw Abort(.notFound, reason: "Image not found in project")
        }

        // Check permission
        let hasPermission = try await req.can("image:read", on: IAMNode(type: .image, id: imageID))

        guard hasPermission else {
            throw Abort(.forbidden, reason: "Access denied to image")
        }

        return ImageResponse(from: image)
    }

    // MARK: - Create Image (Upload or URL Fetch)

    func create(req: Request) async throws -> ImageResponse {
        // Verify project exists and user has create permission
        let projectID = try await req.requireProject().requireID()

        let hasPermission = try await req.can("image:create", on: IAMNode(type: .project, id: projectID))

        guard hasPermission else {
            throw Abort(.forbidden, reason: "Access denied to create images in project")
        }

        // Check content type to determine if this is a file upload or JSON request
        let contentType = req.headers.contentType

        if contentType?.subType == "json" {
            // This route streams multipart uploads. Collect only the JSON
            // branch so validation sees every chunk, with the usual API cap.
            _ = try await req.body.collect(max: req.application.routes.defaultMaxBodySize.value).get()
            return try await createFromURL(req: req, projectID: projectID)
        } else if contentType?.type == "multipart" {
            // Multipart upload
            return try await createFromUpload(req: req, projectID: projectID)
        } else {
            throw Abort(.badRequest, reason: "Expected multipart/form-data or application/json")
        }
    }

    // MARK: - Create from URL Fetch

    private func createFromURL(
        req: Request,
        projectID: UUID
    ) async throws -> ImageResponse {
        let createRequest = try req.content.decodeValidated(CreateImageRequest.self)

        // No source URL means "create an empty image shell" — a metadata-only
        // image whose artifacts (kernel/rootfs/initramfs or a disk-image) are
        // registered afterwards via the artifacts endpoint. This is how a
        // Firecracker image, which has no single downloadable disk, is created.
        guard let sourceURL = createRequest.sourceURL else {
            return try await createEmpty(
                req: req, projectID: projectID, createRequest: createRequest)
        }

        let labels = try await req.authorizedInitialLabels(
            createRequest.labels, in: IAMNode(type: .project, id: projectID), creatingWith: "image:create")

        // Validate URL. The scheme check is a fast client-error; the SSRF guard
        // rejects hosts that resolve to non-public addresses (metadata endpoint,
        // loopback, internal services) before any DB rows are created. The fetch
        // path re-validates at connection time, covering redirects and rebinds.
        guard let url = URL(string: sourceURL) else {
            throw Abort(.badRequest, reason: "Invalid source URL")
        }
        do {
            try await SSRFGuard.validate(
                url: url,
                configuration: req.controlPlaneConfiguration,
                environment: req.application.environment,
                on: req.application.threadPool)
        } catch let error as SSRFGuard.BlockedHostError {
            throw Abort(.badRequest, reason: error.reason)
        }

        // Reject a malformed checksum now rather than after downloading gigabytes
        // only to fail a comparison it could never have passed. Normalised to
        // lowercase so the post-download compare is a plain equality check.
        let expectedChecksum = try createRequest.checksum
            .map(normalizedExpectedChecksum(_:))

        // Extract filename from URL
        let filename = try ImageValidationService.validateFilename(
            url.lastPathComponent.isEmpty ? "image.qcow2" : url.lastPathComponent)

        // Create image record in pending state
        let image = Image(
            name: createRequest.name,
            description: createRequest.description ?? "",
            projectID: projectID,
            architecture: createRequest.architecture ?? .x86_64,
            status: .pending,
            uploadedByID: req.actingUserID,
            defaultCpu: createRequest.defaultCpu,
            defaultMemory: createRequest.defaultMemory,
            defaultDisk: createRequest.defaultDisk,
            defaultCmdline: createRequest.defaultCmdline
        )
        image.annotations = createRequest.annotations ?? [:]
        let artifact = try await req.db.transaction { db -> ImageArtifact in
            try await Self.save(image, by: req.requireMutationActor(), authorized: labels, on: db)

            let imageID = try image.requireID()
            let artifactID = UUID()
            let artifact = ImageArtifact(
                id: artifactID,
                imageID: imageID,
                kind: .diskImage,
                format: nil,
                architecture: image.architecture,
                filename: filename,
                size: 0,
                checksum: "",
                storagePath: ImageObjectKey.artifact(
                    projectId: projectID, imageId: imageID,
                    kind: ArtifactKind.diskImage.protocolValue, objectId: artifactID, filename: filename),
                status: .pending,
                sourceURL: sourceURL,
                expectedChecksum: expectedChecksum
            )
            try await artifact.save(on: db)
            return artifact
        }
        let imageID = try image.requireID()
        image.$artifacts.value = [artifact]

        let imageId = imageID.uuidString

        // Start background fetch
        req.logger.info(
            "Image created for URL fetch",
            metadata: [
                "image_id": .string(imageId),
                "source_url": .string(ImageArtifact.publicSourceURL(sourceURL)),
            ])

        // Queue the fetch asynchronously. If this process dies before the
        // fetch claims the artifact, the recovery sweep dispatches it instead.
        let fetchService = req.imageFetchService
        let artifactID = try artifact.requireID()
        let logger = req.logger
        Task {
            do {
                try await fetchService.startArtifactFetch(artifactId: artifactID)
            } catch {
                logger.error(
                    "Failed to start image fetch: \(error)",
                    metadata: [
                        "image_id": .string(imageId)
                    ])
            }
        }

        return ImageResponse(from: image)
    }

    // MARK: - Create Empty Image Shell

    /// Creates a metadata-only image with no artifacts yet (status `.pending`).
    /// Artifacts are attached afterwards via `uploadArtifact`; the image becomes
    /// `.ready` once its artifact set is bootable by some hypervisor.
    /// Validates a caller-supplied SHA-256 and returns it lowercased.
    ///
    /// Anything that isn't exactly 64 hex characters could never match a real
    /// digest, so it's a client error rather than a download that's doomed to
    /// fail verification later.
    private func normalizedExpectedChecksum(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isHex = trimmed.count == 64 && trimmed.allSatisfy(\.isHexDigit)
        guard isHex else {
            throw Abort(.badRequest, reason: "Checksum must be a 64-character hex SHA-256 digest")
        }
        return trimmed
    }

    /// Saves an image, and answers a name that is taken with a conflict.
    private static func save(
        _ image: Image, by actor: MutationActor, authorized labels: (any AuthorizedLabels)? = nil,
        on db: any Database
    ) async throws {
        do {
            try await image.save(labelsBy: actor, authorized: labels, on: db)
        } catch  where DatabaseTransactionFailure.uniqueConstraint(error) == "uq:images.project_id+images.name" {
            throw Abort(.conflict, reason: "An image named '\(image.name)' already exists in this project")
        }
    }

    private func createEmpty(
        req: Request,
        projectID: UUID,
        createRequest: CreateImageRequest
    ) async throws -> ImageResponse {
        let image = Image(
            name: createRequest.name,
            description: createRequest.description ?? "",
            projectID: projectID,
            architecture: createRequest.architecture ?? .x86_64,
            status: .pending,
            uploadedByID: req.actingUserID,
            defaultCpu: createRequest.defaultCpu,
            defaultMemory: createRequest.defaultMemory,
            defaultDisk: createRequest.defaultDisk,
            defaultCmdline: createRequest.defaultCmdline
        )
        let labels = try await req.authorizedInitialLabels(
            createRequest.labels, in: IAMNode(type: .project, id: projectID), creatingWith: "image:create")
        image.annotations = createRequest.annotations ?? [:]
        try await Self.save(image, by: req.requireMutationActor(), authorized: labels, on: req.db)

        req.logger.info(
            "Empty image shell created",
            metadata: ["image_id": .string(image.id!.uuidString)])

        // Relation isn't loaded yet, but an empty shell has no artifacts anyway.
        image.$artifacts.value = []
        return ImageResponse(from: image)
    }

    // MARK: - Create from File Upload

    private func createFromUpload(
        req: Request,
        projectID: UUID
    ) async throws -> ImageResponse {
        let store = req.application.imageObjectStore

        // Create a temporary image record first to get an ID. Its name has to
        // be unique, or a project could only take one upload at a time.
        let uploadID = UUID()
        let tempImage = Image(
            id: uploadID,
            name: "Uploading \(uploadID.uuidString)",
            description: "",
            projectID: projectID,
            status: .uploading,
            uploadedByID: req.actingUserID
        )
        try await tempImage.save(on: req.db)

        guard let imageID = tempImage.id else {
            throw Abort(.internalServerError, reason: "Failed to create image record")
        }

        // Stream the multipart body straight into the object store rather than
        // buffering it: a 4 GiB image used to cost 4 GiB of control-plane RAM
        // before a single byte was persisted.
        let upload: StreamingMultipartReceiver.Result
        do {
            upload = try await StreamingMultipartReceiver.receive(
                req: req,
                into: store,
                fileFieldName: "file",
                maxBytes: Self.maxUploadBytes,
                validate: { header, _ in try ImageValidationService.validateImport(headerBytes: header) }
            ) { uploadedFilename, _ in
                let validated = try ImageValidationService.validateFilename(uploadedFilename)
                return ImageObjectKey.artifact(
                    projectId: projectID, imageId: imageID,
                    kind: ArtifactKind.diskImage.protocolValue, objectId: UUID(), filename: validated)
            }
        } catch {
            try await tempImage.delete(on: req.db)
            throw error
        }

        // Anything past here failing must not leave the image row behind
        // pointing at bytes nobody will finish describing.
        func failUpload(_ error: any Error) async -> any Error {
            if let key = upload.key {
                try? await store.delete(key: key)
            }
            try? await tempImage.delete(on: req.db)
            return error
        }

        guard let relativePath = upload.key, let uploadedFilename = upload.filename else {
            throw await failUpload(Abort(.badRequest, reason: "No file uploaded"))
        }
        let filename: String
        do {
            filename = try ImageValidationService.validateFilename(uploadedFilename)
        } catch {
            throw await failUpload(error)
        }
        let checksum = upload.checksum
        let size = upload.size

        // Held to the same ceilings as the JSON path's `CreateImageRequest`:
        // this is the same create endpoint reached through a different content
        // type, so it must not be the one that persists an unbounded name.
        // Rejections go through `failUpload` — the row and its bytes already
        // exist by now, and a 400 must not leave either behind.
        let name: String
        let description: String
        let defaultCmdline: String?
        let labels: AuthorizedInitialLabels
        let annotations: [String: String]?
        do {
            name = try Validate.name(upload.field("name") ?? "Unnamed Image")
            description = try Validate.text(upload.field("description")) ?? ""
            defaultCmdline = try Validate.text(upload.field("defaultCmdline"), "defaultCmdline")
            let requestedLabels = try Self.jsonField("labels", of: upload)
            annotations = try Self.jsonField("annotations", of: upload)
            try Validate.labels(requestedLabels, annotations: annotations)
            labels = try await req.authorizedInitialLabels(
                requestedLabels, in: IAMNode(type: .project, id: projectID), creatingWith: "image:create")
        } catch {
            throw await failUpload(error)
        }

        var architecture: CPUArchitecture = .x86_64
        if let archString = upload.field("architecture") {
            guard let arch = CPUArchitecture(rawValue: archString) else {
                throw await failUpload(
                    Abort(.badRequest, reason: "Unknown architecture '\(archString)'"))
            }
            architecture = arch
        }

        let defaultCpu = upload.field("defaultCpu").flatMap(Int.init)
        let defaultMemory = upload.field("defaultMemory").flatMap(Int64.init)
        let defaultDisk = upload.field("defaultDisk").flatMap(Int64.init)

        // Detect the format from the file header; an explicit claim overrides it,
        // but only where detection can't contradict it. Two ways it can:
        // another format's signature is present, or the claimed format is one
        // that must carry a signature and doesn't. `.raw` on its own means "no
        // signature matched", which disproves nothing by itself — a raw image
        // and a flat VMDK are equally headerless.
        let detectedFormat = ImageValidationService.detectFormat(fromHeader: upload.headerBytes)
        var format = detectedFormat
        if let formatString = upload.field("format") {
            guard let claimed = ImageFormat(rawValue: formatString) else {
                throw await failUpload(
                    Abort(.badRequest, reason: "Unknown disk format '\(formatString)'"))
            }
            if detectedFormat != claimed {
                let contradicted =
                    detectedFormat != .raw
                    || ImageValidationService.mustHaveHeaderSignature(claimed)
                if contradicted {
                    throw await failUpload(
                        Abort(
                            .badRequest,
                            reason:
                                "Disk format mismatch: file header is \(detectedFormat.rawValue), but '\(claimed.rawValue)' was specified"
                        ))
                }
            }
            format = claimed
        }

        // Update image metadata. File metadata lives only on the artifact row.
        tempImage.name = name
        tempImage.description = description
        tempImage.architecture = architecture
        tempImage.defaultCpu = defaultCpu
        tempImage.defaultMemory = defaultMemory
        tempImage.defaultDisk = defaultDisk
        tempImage.defaultCmdline = defaultCmdline
        tempImage.annotations = annotations ?? [:]

        let virtualSize = ImageValidationService.virtualSize(
            format: format, storedSize: size, headerBytes: upload.headerBytes)

        do {
            try await Self.save(tempImage, by: req.requireMutationActor(), authorized: labels, on: req.db)

            // Register the uploaded file as this image's disk-image artifact so the
            // typed artifact set is the source of truth for what an agent fetches.
            let diskArtifact = ImageArtifact(
                imageID: imageID,
                kind: .diskImage,
                format: format,
                architecture: architecture,
                filename: filename,
                size: size,
                virtualSize: virtualSize,
                checksum: checksum,
                storagePath: relativePath
            )
            try await diskArtifact.save(on: req.db)
            try await tempImage.recomputeStatus(on: req.db)
        } catch {
            throw await failUpload(error)
        }

        req.logger.info(
            "Image uploaded successfully",
            metadata: [
                "image_id": .string(imageID.uuidString),
                "filename": .string(filename),
                "size": .stringConvertible(size),
                "format": .string(format.rawValue),
            ])

        return ImageResponse(from: tempImage)
    }

    /// Labels or annotations sent beside an uploaded file: a form field holds
    /// only text, so each is a JSON object.
    private static func jsonField(
        _ name: String, of upload: StreamingMultipartReceiver.Result
    ) throws -> [String: String]? {
        guard let text = upload.field(name) else { return nil }
        guard let value = try? JSONDecoder().decode([String: String].self, from: Data(text.utf8)) else {
            throw Abort(.badRequest, reason: "'\(name)' must be a JSON object with text values")
        }
        return value
    }

    // MARK: - Upload Artifact

    /// Registers (or replaces) a single typed artifact on an existing image.
    ///
    /// This is what makes an image usable by direct-kernel-boot hypervisors:
    /// upload a `kernel` and a `rootfs` (and optionally an `initramfs`) to make
    /// the image Firecracker-compatible. Uploading a `disk-image` replaces the
    /// QEMU boot disk. The image transitions to `.ready` once its artifact set
    /// satisfies at least one hypervisor.
    func uploadArtifact(req: Request) async throws -> ImageResponse {
        let projectID = try req.requireUUIDParameter("projectID", reason: "Invalid project or image ID")
        let imageID = try req.requireUUIDParameter("imageID", reason: "Invalid project or image ID")

        guard let image = try await Image.find(imageID, on: req.db) else {
            throw Abort(.notFound, reason: "Image not found")
        }
        guard image.$project.id == projectID else {
            throw Abort(.notFound, reason: "Image not found in project")
        }

        let hasPermission = try await req.can("image:update", on: IAMNode(type: .image, id: imageID))
        guard hasPermission else {
            throw Abort(.forbidden, reason: "Access denied to update image")
        }

        // The object key embeds the artifact kind, which is resolved before any
        // bytes are written. `?kind=` wins so the caller can be order-independent;
        // otherwise the `kind` form field must precede the file part.
        let queryKind = try? req.query.get(String.self, at: "kind")

        let store = req.application.imageObjectStore
        let upload = try await StreamingMultipartReceiver.receive(
            req: req,
            into: store,
            fileFieldName: "file",
            maxBytes: Self.maxUploadBytes,
            validate: { header, fields in
                let kind = queryKind ?? fields["kind"]
                if kind == ArtifactKind.diskImage.protocolValue || kind == ArtifactKind.rootfs.protocolValue {
                    try ImageValidationService.validateImport(headerBytes: header)
                }
            }
        ) { uploadedFilename, fields in
            guard let kindString = queryKind ?? fields["kind"] else {
                throw Abort(
                    .badRequest,
                    reason:
                        "Artifact kind is required before the file part — send it as a `kind` query parameter, or as a `kind` form field ordered ahead of `file`"
                )
            }
            guard ArtifactKind(rawValue: kindString) != nil else {
                throw Abort(.badRequest, reason: "Unknown artifact kind '\(kindString)'")
            }
            let validated = try ImageValidationService.validateArtifactFilename(uploadedFilename)
            return ImageObjectKey.artifact(
                projectId: projectID, imageId: imageID, kind: kindString, objectId: UUID(),
                filename: validated)
        }

        func failUpload(_ error: any Error) async -> any Error {
            if let key = upload.key {
                try? await store.delete(key: key)
            }
            return error
        }

        // Read the same snapshot the key was built from, so the recorded kind
        // can't disagree with where the bytes actually went.
        guard let kindString = queryKind ?? upload.fieldsBeforeFile["kind"],
            let kind = ArtifactKind(rawValue: kindString)
        else {
            throw await failUpload(
                Abort(.badRequest, reason: "Missing or unknown artifact kind"))
        }
        guard let relativePath = upload.key, let uploadedFilename = upload.filename else {
            throw Abort(.badRequest, reason: "No file uploaded")
        }
        let filename: String
        do {
            filename = try ImageValidationService.validateArtifactFilename(uploadedFilename)
        } catch {
            throw await failUpload(error)
        }
        let checksum = upload.checksum
        let size = upload.size

        // Disk-like artifacts carry a format (qcow2/raw); kernel/initramfs are opaque.
        let format: ImageFormat?
        switch kind {
        case .diskImage, .rootfs:
            format = ImageValidationService.detectFormat(fromHeader: upload.headerBytes)
        case .kernel, .initramfs:
            format = nil
        case .unspecified, .UNRECOGNIZED:
            throw await failUpload(Abort(.badRequest, reason: "Unknown artifact kind"))
        }
        let virtualSize = format.flatMap {
            ImageValidationService.virtualSize(
                format: $0, storedSize: size, headerBytes: upload.headerBytes)
        }

        let artifact = ImageArtifact(
            imageID: imageID,
            kind: kind,
            format: format,
            architecture: image.architecture,
            filename: filename,
            size: size,
            virtualSize: virtualSize,
            checksum: checksum,
            storagePath: relativePath
        )
        // The upload wrote to a key of its own, so the artifact it replaces
        // keeps its bytes until this commits, and then they are collected.
        let replacement: ArtifactReplacement
        do {
            replacement = try await Self.replaceArtifact(
                imageID: imageID, kind: kind, with: artifact, on: req.db)
        } catch {
            throw await failUpload(error)
        }
        await Self.finishReplacement(replacement, app: req.application)

        try await image.recomputeStatus(on: req.db)

        req.logger.info(
            "Image artifact uploaded",
            metadata: [
                "image_id": .string(imageID.uuidString),
                "kind": .string(kind.protocolValue),
                "filename": .string(filename),
                "size": .stringConvertible(size),
            ])

        try await image.$artifacts.load(on: req.db)
        return ImageResponse(from: image)
    }

    // MARK: - Fetch Artifact from URL

    /// Registers a typed artifact to be fetched from a URL in the background.
    /// Creates a `pending` artifact immediately and returns 200 with the image;
    /// the artifact becomes `ready` (and the image bootable) once the download
    /// completes. Replaces any existing artifact of the same kind.
    func fetchArtifact(req: Request) async throws -> ImageResponse {
        let projectID = try req.requireUUIDParameter("projectID", reason: "Invalid project or image ID")
        let imageID = try req.requireUUIDParameter("imageID", reason: "Invalid project or image ID")

        guard let image = try await Image.find(imageID, on: req.db) else {
            throw Abort(.notFound, reason: "Image not found")
        }
        guard image.$project.id == projectID else {
            throw Abort(.notFound, reason: "Image not found in project")
        }

        let hasPermission = try await req.can("image:update", on: IAMNode(type: .image, id: imageID))
        guard hasPermission else {
            throw Abort(.forbidden, reason: "Access denied to update image")
        }

        let fetchRequest = try req.content.decode(ArtifactFetchRequest.self)
        guard let kind = ArtifactKind(rawValue: fetchRequest.kind) else {
            throw Abort(.badRequest, reason: "Unknown artifact kind '\(fetchRequest.kind)'")
        }
        guard let url = URL(string: fetchRequest.sourceURL) else {
            throw Abort(.badRequest, reason: "Invalid source URL")
        }
        // Reject SSRF targets up front; the fetch path re-checks each redirect hop.
        do {
            try await SSRFGuard.validate(
                url: url,
                configuration: req.controlPlaneConfiguration,
                environment: req.application.environment,
                on: req.application.threadPool)
        } catch let error as SSRFGuard.BlockedHostError {
            throw Abort(.badRequest, reason: error.reason)
        }
        let filename = try ImageValidationService.validateArtifactFilename(
            url.lastPathComponent.isEmpty ? kind.protocolValue : url.lastPathComponent)
        let expectedChecksum = try fetchRequest.checksum.map(normalizedExpectedChecksum(_:))

        // The storage layout mirrors uploaded artifacts, with this artifact's
        // own object id so the fetch never shares a key with another writer.
        let artifactId = UUID()
        let relativePath = ImageObjectKey.artifact(
            projectId: projectID, imageId: imageID, kind: kind.protocolValue,
            objectId: artifactId, filename: filename)

        // Create the artifact in a pending state; the background fetch fills in
        // size/checksum/format and flips it to ready.
        let artifact = ImageArtifact(
            id: artifactId,
            imageID: imageID,
            kind: kind,
            format: nil,
            architecture: image.architecture,
            filename: filename,
            size: 0,
            checksum: "",
            storagePath: relativePath,
            status: .pending,
            sourceURL: fetchRequest.sourceURL,
            expectedChecksum: expectedChecksum
        )
        // Replace any existing artifact of this kind (unique on image_id, kind).
        let replacement = try await Self.replaceArtifact(
            imageID: imageID, kind: kind, with: artifact, on: req.db)
        await Self.finishReplacement(replacement, app: req.application)

        // Removing a prior ready artifact may drop the image below bootable.
        try await image.recomputeStatus(on: req.db)

        let fetchService = req.imageFetchService
        let logger = req.logger
        Task {
            do {
                try await fetchService.startArtifactFetch(artifactId: artifactId)
            } catch {
                logger.error(
                    "Failed to start artifact fetch: \(error)",
                    metadata: ["artifact_id": .string(artifactId.uuidString)])
            }
        }

        req.logger.info(
            "Artifact fetch queued",
            metadata: [
                "image_id": .string(imageID.uuidString),
                "kind": .string(kind.protocolValue),
                "source_url": .string(ImageArtifact.publicSourceURL(fetchRequest.sourceURL)),
            ])

        try await image.$artifacts.load(on: req.db)
        return ImageResponse(from: image)
    }

    // MARK: - Delete Artifact

    /// Removes a single typed artifact from an image, deleting its stored file
    /// and recomputing whether the image is still bootable.
    func deleteArtifact(req: Request) async throws -> ImageResponse {
        let projectID = try req.requireUUIDParameter("projectID", reason: "Invalid project, image, or artifact kind")
        let imageID = try req.requireUUIDParameter("imageID", reason: "Invalid project, image, or artifact kind")
        guard let kindString = req.parameters.get("kind")
        else {
            throw Abort(.badRequest, reason: "Invalid project, image, or artifact kind")
        }
        guard let kind = ArtifactKind(rawValue: kindString) else {
            throw Abort(.badRequest, reason: "Unknown artifact kind '\(kindString)'")
        }

        guard let image = try await Image.find(imageID, on: req.db) else {
            throw Abort(.notFound, reason: "Image not found")
        }
        guard image.$project.id == projectID else {
            throw Abort(.notFound, reason: "Image not found in project")
        }

        let hasPermission = try await req.can("image:update", on: IAMNode(type: .image, id: imageID))
        guard hasPermission else {
            throw Abort(.forbidden, reason: "Access denied to update image")
        }

        guard let artifact = try await image.$artifacts.query(on: req.db).filter(\.$kind == kind).first() else {
            throw Abort(.notFound, reason: "Image has no \(kind.protocolValue) artifact")
        }

        // The row goes, and the intent to remove its bytes is recorded, in one
        // transaction: a store failure now only delays the removal (STR-369).
        let artifactID = try artifact.requireID()
        let intent = try await req.db.transaction { db -> ImageObjectCleanup.Intent? in
            let intent = try await ImageObjectCleanup.recordArtifactDeletion(artifactID: artifactID, on: db)
            try await artifact.delete(on: db)
            return intent
        }
        await req.imageFetchService.cancelArtifactFetch(artifactId: artifactID)
        await ImageObjectCleanup.attempt(intent.map { [$0] } ?? [], app: req.application)
        await CephImageBaseService(app: req.application).removeOrphansNow()

        try await image.recomputeStatus(on: req.db)

        req.logger.info(
            "Image artifact deleted",
            metadata: ["image_id": .string(imageID.uuidString), "kind": .string(kind.protocolValue)])

        try await image.$artifacts.load(on: req.db)
        return ImageResponse(from: image)
    }

    // MARK: - Artifact replacement

    struct ArtifactReplacement: Sendable {
        let replacedArtifactID: UUID?
        let cleanup: ImageObjectCleanup.Intent?
    }

    /// Swaps in `artifact` as the image's artifact of `kind` in one
    /// transaction, recording the intent to collect the replaced artifact's
    /// bytes. The new row names a key no earlier writer used, and a fetch still
    /// running for the old row loses its lease with the row, so neither can
    /// overwrite or delete the other's bytes (STR-368).
    static func replaceArtifact(
        imageID: UUID, kind: ArtifactKind, with artifact: ImageArtifact, on db: any Database
    ) async throws -> ArtifactReplacement {
        try await db.transaction { db in
            // One replacement of an image at a time, so that the second of two
            // uploads replaces the first one's artifact.
            guard try await Image.lockRow(imageID, on: db) else {
                throw Abort(.notFound, reason: "Image not found")
            }
            var replacedID: UUID?
            var cleanup: ImageObjectCleanup.Intent?
            if let existing = try await ImageArtifact.query(on: db)
                .filter(\.$image.$id == imageID)
                .filter(\.$kind == kind)
                .first()
            {
                let existingID = try existing.requireID()
                replacedID = existingID
                cleanup = try await ImageObjectCleanup.recordArtifactDeletion(artifactID: existingID, on: db)
                try await existing.delete(on: db)
            }
            try await artifact.save(on: db)
            return ArtifactReplacement(replacedArtifactID: replacedID, cleanup: cleanup)
        }
    }

    /// After the replacement commits: stop any local fetch of the old row and
    /// make the first attempt at removing its bytes.
    static func finishReplacement(_ replacement: ArtifactReplacement, app: Application) async {
        if let replaced = replacement.replacedArtifactID {
            await app.imageFetchService.cancelArtifactFetch(artifactId: replaced)
        }
        if let cleanup = replacement.cleanup {
            await ImageObjectCleanup.attempt([cleanup], app: app)
        }
    }

    // MARK: - Update Image

    func update(req: Request) async throws -> ImageResponse {
        let projectID = try req.requireUUIDParameter("projectID", reason: "Invalid project or image ID")
        let imageID = try req.requireUUIDParameter("imageID", reason: "Invalid project or image ID")

        guard let image = try await Image.find(imageID, on: req.db) else {
            throw Abort(.notFound, reason: "Image not found")
        }

        // Verify image belongs to the project
        guard image.$project.id == projectID else {
            throw Abort(.notFound, reason: "Image not found in project")
        }

        // Check permission
        let hasPermission = try await req.can("image:update", on: IAMNode(type: .image, id: imageID))

        guard hasPermission else {
            throw Abort(.forbidden, reason: "Access denied to update image")
        }

        let updateRequest = try req.content.decodeValidated(UpdateImageRequest.self)

        if let name = updateRequest.name {
            image.name = name
        }
        if let description = updateRequest.description {
            image.description = description
        }
        if let architecture = updateRequest.architecture {
            image.architecture = architecture
        }
        if let cpu = updateRequest.defaultCpu {
            image.defaultCpu = cpu
        }
        if let memory = updateRequest.defaultMemory {
            image.defaultMemory = memory
        }
        if let disk = updateRequest.defaultDisk {
            image.defaultDisk = disk
        }
        if let cmdline = updateRequest.defaultCmdline {
            image.defaultCmdline = cmdline
        }
        let labels = try await req.authorizedLabelChange(
            updateRequest.labels, of: image, at: IAMNode(type: .image, id: imageID))
        if let annotations = updateRequest.annotations { image.annotations = annotations }

        try await Self.save(image, by: req.requireMutationActor(), authorized: labels, on: req.db)
        try await image.recomputeStatus(on: req.db)

        req.logger.info("Image updated", metadata: ["image_id": .string(imageID.uuidString)])

        return ImageResponse(from: image)
    }

    // MARK: - Delete Image

    func delete(req: Request) async throws -> HTTPStatus {
        let projectID = try req.requireUUIDParameter("projectID", reason: "Invalid project or image ID")
        let imageID = try req.requireUUIDParameter("imageID", reason: "Invalid project or image ID")

        guard let image = try await Image.find(imageID, on: req.db) else {
            throw Abort(.notFound, reason: "Image not found")
        }

        // Verify image belongs to the project
        guard image.$project.id == projectID else {
            throw Abort(.notFound, reason: "Image not found in project")
        }

        // Check permission
        let hasPermission = try await req.can("image:delete", on: IAMNode(type: .image, id: imageID))

        guard hasPermission else {
            throw Abort(.forbidden, reason: "Access denied to delete image")
        }

        let artifactIDs = try await ImageArtifact.query(on: req.db)
            .filter(\.$image.$id == imageID)
            .all(\.$id)

        // Delete from database, dropping the image node's bindings in the same
        // transaction. Bindings have no FK to the row they protect, so a delete
        // that skips this leaks them permanently (STR-112).
        //
        // The intent to delete every object under the image's prefix commits
        // with it (STR-369). A 204 therefore means the rows are gone and byte
        // removal is durably scheduled: attempted once below, and retried by
        // the maintenance sweep until the store confirms it.
        let prefix = ImageObjectKey.imagePrefix(projectId: projectID, imageId: imageID)
        let intent = try await req.db.transaction { db in
            let intent = try await ImageObjectCleanup.recordImageDeletion(
                imageID: imageID, prefix: prefix, on: db)
            try await RoleBindingService.revokeAll(nodeType: .image, nodeID: imageID, on: db)
            try await image.delete(on: db)
            return intent
        }
        for artifactID in artifactIDs {
            await req.imageFetchService.cancelArtifactFetch(artifactId: artifactID)
        }
        await ImageObjectCleanup.attempt([intent], app: req.application)
        await CephImageBaseService(app: req.application).removeOrphansNow()

        req.logger.info("Image deleted", metadata: ["image_id": .string(imageID.uuidString)])

        return .noContent
    }

    // MARK: - Download Image

    func download(req: Request) async throws -> Response {
        let projectID = try req.requireUUIDParameter("projectID", reason: "Invalid project or image ID")
        let imageID = try req.requireUUIDParameter("imageID", reason: "Invalid project or image ID")

        guard let artifactParam = req.query[String.self, at: "artifact"] else {
            throw Abort(.badRequest, reason: "An artifact query parameter is required")
        }
        guard let artifactKind = ArtifactKind(rawValue: artifactParam) else {
            throw Abort(.badRequest, reason: "Unknown artifact kind '\(artifactParam)'")
        }

        // Agent path: a forwarded client certificate means the request came
        // through the Envoy mTLS listener. Authenticate the SVID (issue #493).
        //
        // Authorization is scoped to what the agent was actually handed
        // (issue #562): the control plane records a grant whenever it emits
        // download URLs to an agent — in a desired-state sync for a VM placed
        // on it, or in a volume create it was asked to service — and only
        // those images are fetchable. An enrolled agent is still a trusted
        // hypervisor node, but a node that runs no workload from an image has
        // no reason to read its bytes, which is what a deployment separating
        // mutually untrusting tenants across agents needs.
        //
        // Never fall through to session auth on failure: a request carrying
        // XFCC that doesn't verify is a spoofing attempt, not a browser.
        if AgentMTLSAuthenticator.hasClientCertificate(req) {
            let agent = try await AgentMTLSAuthenticator.authenticateAgent(req: req)

            try await authorizeAgentImageFetch(req: req, agent: agent, imageID: imageID)

            req.logger.info(
                "Agent downloading image via SVID mTLS",
                metadata: [
                    "imageId": .string(imageID.uuidString),
                    "strato.agent.identity": .string(agent.identity.key),
                    "artifact": .string(artifactKind.protocolValue),
                ])

            return try await serveImageFile(
                req: req, imageID: imageID, projectID: projectID, artifactKind: artifactKind)
        }

        // The middleware lets this path through for agents, so anybody can get
        // here. Ask who it is before saying whether the image exists.
        _ = try req.requireActingPrincipal()

        // Existence before permission: the evaluator resolves grants through
        // the image's ancestor chain, so a nonexistent image can only ever
        // deny — a plain 404 is the accurate answer (and the pre-cutover
        // behavior).
        guard try await Image.find(imageID, on: req.db) != nil else {
            throw Abort(.notFound, reason: "Image not found")
        }

        let hasPermission = try await req.can("image:download", on: IAMNode(type: .image, id: imageID))

        guard hasPermission else {
            throw Abort(.forbidden, reason: "Access denied to download image")
        }

        return try await serveImageFile(req: req, imageID: imageID, projectID: projectID, artifactKind: artifactKind)
    }

    // MARK: - Agent fetch authorization (issue #562)

    /// Allow an authenticated agent to fetch an image only when the control
    /// plane has handed it that image's download URLs — a VM placed on it that
    /// boots from the image, or a volume create it was asked to service. The
    /// grant is written at the moment the URLs are emitted, so this can never
    /// be tighter than what a sync legitimately gave the agent, and it carries
    /// a grace window (`imageDownloadGrantTTLSeconds`) so a placement revoked
    /// mid-pull doesn't break a download already in flight.
    ///
    /// Fails **open** when the coordination store can't answer: grants live in
    /// Valkey, and a Valkey outage must degrade image pulls to the pre-#562
    /// trust model rather than stall every VM create in the fleet. A store
    /// that answers but has lost the grant (flush, restart) denies once; the
    /// next full desired-state fetch rewrites it and the agent's retry succeeds.
    private func authorizeAgentImageFetch(req: Request, agent: AuthenticatedAgent, imageID: UUID) async throws {
        let agentName = agent.identity.key
        // Grants are keyed by the agent's row id — the same identifier VM
        // placement and volume replicas use — so a rename cannot orphan them.
        // The row is resolved by the SVID's full identity, not its bare name:
        // two organizations may each run an `agent-1` (issue #613), and their
        // download grants must never resolve to each other's row.
        guard
            let agentRow = try await Agent.query(on: req.db)
                .filter(\.$trustDomain == agent.identity.trustDomain)
                .filter(\.$name == agent.identity.name)
                .first(),
            let agentId = agentRow.id?.uuidString
        else {
            req.logger.warning(
                "Image download from an agent identity with no registered agent",
                metadata: [
                    "strato.agent.identity": .string(agentName),
                    "imageId": .string(imageID.uuidString),
                ])
            throw Abort(.forbidden, reason: "Image is not assigned to this agent")
        }

        let granted = await req.application.coordination.hasImageDownloadGrant(
            agentId: agentId, imageId: imageID)

        guard let granted else {
            req.logger.warning(
                "Coordination store could not answer an image download grant; allowing the fetch",
                metadata: [
                    "strato.agent.identity": .string(agentName),
                    "imageId": .string(imageID.uuidString),
                ])
            return
        }

        guard granted else {
            req.logger.warning(
                "Agent requested an image it has not been assigned",
                metadata: [
                    "strato.agent.identity": .string(agentName),
                    "imageId": .string(imageID.uuidString),
                ])
            throw Abort(.forbidden, reason: "Image is not assigned to this agent")
        }
    }

    // MARK: - Serve Image File (shared helper)

    private func serveImageFile(
        req: Request, imageID: UUID, projectID: UUID, artifactKind: ArtifactKind
    ) async throws -> Response {
        guard let image = try await Image.find(imageID, on: req.db) else {
            throw Abort(.notFound, reason: "Image not found")
        }

        // Verify image belongs to the project
        guard image.$project.id == projectID else {
            throw Abort(.notFound, reason: "Image not found in project")
        }

        // Verify image is ready
        guard image.status == .ready else {
            throw Abort(.badRequest, reason: "Image is not ready for download. Status: \(image.status.rawValue)")
        }

        let store = req.application.imageObjectStore

        guard
            let artifact = try await image.$artifacts.query(on: req.db)
                .filter(\.$kind == artifactKind)
                .filter(\.$status == .ready)
                .first()
        else {
            throw Abort(.notFound, reason: "Image has no ready \(artifactKind.protocolValue) artifact")
        }
        return try await store.stream(
            key: artifact.storagePath, filename: artifact.filename, on: req)
    }

    // MARK: - Get Image Status

    func status(req: Request) async throws -> ImageStatusResponse {
        let projectID = try req.requireUUIDParameter("projectID", reason: "Invalid project or image ID")
        let imageID = try req.requireUUIDParameter("imageID", reason: "Invalid project or image ID")

        guard let image = try await Image.find(imageID, on: req.db) else {
            throw Abort(.notFound, reason: "Image not found")
        }

        // Verify image belongs to the project
        guard image.$project.id == projectID else {
            throw Abort(.notFound, reason: "Image not found in project")
        }

        // Check permission
        let hasPermission = try await req.can("image:read", on: IAMNode(type: .image, id: imageID))

        guard hasPermission else {
            throw Abort(.forbidden, reason: "Access denied to image")
        }

        try await image.$artifacts.load(on: req.db)
        return ImageStatusResponse(from: image)
    }
}

// MARK: - Helper Types

/// JSON body for registering a single typed artifact fetched from a URL.
struct ArtifactFetchRequest: Content {
    /// Raw value of `ArtifactKind` (disk-image/kernel/rootfs/initramfs).
    let kind: String
    let sourceURL: String
    let checksum: String?

    init(kind: String, sourceURL: String, checksum: String? = nil) {
        self.kind = kind
        self.sourceURL = sourceURL
        self.checksum = checksum
    }
}

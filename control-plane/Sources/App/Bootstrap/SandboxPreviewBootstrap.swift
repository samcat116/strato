import Vapor

extension Application {
    private struct SandboxPreviewsKey: StorageKey { typealias Value = SandboxPreviews }
    private struct SandboxPreviewListenerKey: StorageKey { typealias Value = SandboxPreviewListener }

    /// `nil` unless `SANDBOX_PREVIEW_ORIGIN` is set.
    var sandboxPreviews: SandboxPreviews? {
        get { storage[SandboxPreviewsKey.self] }
        set { setStorageValue(SandboxPreviewsKey.self, to: newValue) }
    }

    var sandboxPreviewListener: SandboxPreviewListener? {
        get { storage[SandboxPreviewListenerKey.self] }
        set { setStorageValue(SandboxPreviewListenerKey.self, to: newValue) }
    }

    /// Reads `SANDBOX_PREVIEW_ORIGIN`. A wrong value stops the boot.
    func configureSandboxPreviews(
        origin: String?, stratoOrigin: String,
        accessAnswerLifetime: Duration = SandboxPreviewAccess.defaultAnswerLifetime
    ) async throws {
        guard let origin = origin?.trimmingCharacters(in: .whitespaces), !origin.isEmpty else { return }
        let address: SandboxPreviewAddress
        do {
            address = try SandboxPreviewAddress(origin, stratoOrigin: stratoOrigin)
        } catch {
            throw ControlPlaneConfigurationError.invalidValue(
                key: ControlPlaneStringKey.sandboxPreviewOrigin.rawValue, raw: origin, expected: "\(error)")
        }
        let secret = try await AppSetting.secret(named: AppSetting.sandboxPreviewKey, on: db)
        sandboxPreviews = SandboxPreviews(
            address: address, stratoOrigin: stratoOrigin,
            signer: SandboxPreviewSigner(
                key: secretsEncryption.signingKey(from: secret, purpose: "strato sandbox previews")),
            access: SandboxPreviewAccess(app: self, answerLifetime: accessAnswerLifetime), app: self)
        lifecycle.use(SandboxPreviewLifecycleHandler())
    }

    /// Port 0 picks a free one.
    func startSandboxPreviews(host: String = "0.0.0.0", port: Int) async throws {
        guard let sandboxPreviews, sandboxPreviewListener == nil else { return }
        let listener = try await SandboxPreviewListener.start(
            sandboxPreviews, host: host, port: port, on: eventLoopGroup, logger: logger)
        sandboxPreviewListener = listener
        logger.notice(
            "Serving sandbox previews", metadata: ["address": .string("\(listener.localAddress?.description ?? "")")])
    }
}

struct SandboxPreviewLifecycleHandler: LifecycleHandler {
    func didBootAsync(_ application: Application) async throws {
        // Operator commands boot the application too, beside a running server.
        let command = application.environment.commandInput.arguments.first
        guard application.environment != .testing, command == nil || command == "serve" else { return }
        try await application.startSandboxPreviews(port: application.controlPlaneConfiguration.int(.sandboxPreviewPort))
    }

    func shutdownAsync(_ application: Application) async {
        await application.sandboxPreviewListener?.stop()
    }
}

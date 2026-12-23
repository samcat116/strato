import Foundation
import ServiceLifecycle
import Vapor

/// `App dns-export`: keep a directory of zone files current for the CoreDNS that
/// answers outside clients (STR-427, ADR 0016).
///
/// It runs beside the control plane and only talks to it over HTTP, so
/// `ControlPlaneMain` starts it without the database, Valkey or any of the
/// control plane's background work.
struct DNSExportCommand: AsyncCommand {
    static let name = "dns-export"

    struct Signature: CommandSignature {
        @Option(name: "control-plane-url", help: "Where to reach the control plane, e.g. http://control-plane:8080.")
        var controlPlaneURL: String?

        @Option(name: "directory", help: "The directory to keep zone files in.")
        var directory: String?

        @Flag(name: "once", help: "Write the files once and exit, for an init container.")
        var once: Bool
    }

    var help: String {
        "Write the DNS zones outside clients may resolve as zone files, whenever they change."
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let app = context.application
        guard let controlPlaneURL = signature.controlPlaneURL, let directory = signature.directory else {
            throw Abort(.badRequest, reason: "dns-export needs --control-plane-url and --directory")
        }
        guard let token = app.controlPlaneConfiguration.string(.dnsExportToken), !token.isEmpty else {
            throw Abort(.badRequest, reason: "dns-export needs DNS_EXPORT_TOKEN, the same value as the control plane's")
        }
        let exporter = DNSZoneExporter(
            client: app.client,
            controlPlaneURL: controlPlaneURL.hasSuffix("/") ? String(controlPlaneURL.dropLast()) : controlPlaneURL,
            token: token,
            directory: DNSZoneFileDirectory(url: URL(filePath: directory, directoryHint: .isDirectory)),
            logger: app.logger)
        if signature.once {
            try await exporter.runOnce()
        } else {
            // As PID 1 in a container the process gets no default signal
            // handling, so SIGTERM would otherwise be ignored until SIGKILL.
            try await ServiceGroup(
                services: [exporter], gracefulShutdownSignals: [.sigterm, .sigint], logger: app.logger
            ).run()
        }
    }
}

import Foundation
import NIOCore
import NIOPosix
import Vapor

/// Process entry point for the control plane. It lives in the `App` library,
/// rather than the `Run` executable that calls it, because the test-support
/// target imports `App`: SwiftPM's default build system (6.4+) does not let a
/// non-test target import an executable target's module.
public enum ControlPlaneMain {
    public static func run() async throws {
        var env = try Environment.detect()
        let environmentVariables = ProcessInfo.processInfo.environment
        let controlPlaneConfiguration = try await ControlPlaneConfiguration.load(
            environmentVariables: environmentVariables,
            for: env)
        let replicaID = UUID().uuidString
        let observability = try PreparedControlPlaneObservability.prepare(
            controlPlaneConfiguration: controlPlaneConfiguration,
            environment: env,
            replicaID: replicaID)

        // Application.make constructs the logger retained by Vapor, so the one
        // process-global logging decision must happen first. It always includes
        // the console and adds the OTLP handler when configured.
        try observability.bootstrapLogging(from: &env)

        let app = try await Application.make(env)
        app.replicaID = replicaID

        // This attempts to install NIO as the Swift Concurrency global executor.
        // You can enable it if you'd like to reduce the amount of context switching between NIO and Swift Concurrency.
        // Note: this has caused issues with some libraries that use `.wait()` and cleanly shutting down.
        // If enabled, you should be careful about calling async functions before this point as it can cause assertion failures.
        // let executorTakeoverSuccess = NIOSingletons.unsafeTryInstallSingletonPosixEventLoopGroupAsConcurrencyGlobalExecutor()
        // app.logger.debug("Tried to install SwiftNIO's EventLoopGroup as Swift's global concurrency executor", metadata: ["success": .stringConvertible(executorTakeoverSuccess)])

        do {
            if env.commandInput.arguments.first == DNSExportCommand.name {
                try app.bootstrapFoundation(
                    resolvedConfiguration: controlPlaneConfiguration, preparedObservability: observability)
                app.asyncCommands.use(DNSExportCommand(), as: DNSExportCommand.name)
            } else if env.commandInput.arguments.first == UpdateCheckCommand.name {
                try app.bootstrapFoundation(
                    resolvedConfiguration: controlPlaneConfiguration, preparedObservability: observability)
                try await app.bootstrapDatabaseWithoutMigrating()
                app.asyncCommands.use(UpdateCheckCommand(), as: UpdateCheckCommand.name)
            } else {
                try await configure(
                    app,
                    resolvedConfiguration: controlPlaneConfiguration,
                    preparedObservability: observability)
            }
        } catch {
            app.logger.report(error: error)
            try? await app.asyncShutdown()
            throw error
        }
        do {
            try await app.execute()
        } catch is UpdateCheckCommand.Blocked {
            // It has said why. Thrown on, it would end in a crash report.
            try await app.asyncShutdown()
            exit(UpdateCheckCommand.blockedExitCode)
        }
        try await app.asyncShutdown()
    }
}

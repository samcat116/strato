// swift-tools-version:6.4
import PackageDescription

let package = Package(
    name: "strato",
    platforms: [
        // macOS 15+ required by grpc-swift-2 (SPIRE server API client);
        // production runs on Linux, so this only affects local dev builds.
        .macOS(.v15)
    ],
    products: [
        .executable(name: "App", targets: ["Run"])
    ],
    dependencies: [
        // StratoShared for common models and protocols
        .package(path: "../shared"),
        .package(url: "https://github.com/vapor/vapor.git", from: "4.122.0"),
        .package(url: "https://github.com/vapor/fluent.git", from: "4.13.0"),
        .package(url: "https://github.com/vapor/fluent-postgres-driver.git", from: "2.12.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.101.0"),
        .package(url: "https://github.com/swift-server/webauthn-swift.git", branch: "main"),
        .package(url: "https://github.com/samcat116/swift-scim.git", branch: "main"),
        .package(url: "https://github.com/vapor/jwt.git", from: "5.1.0"),
        .package(
            url: "https://github.com/samcat116/swift-ssf.git",
            revision: "1ab3d1e612a2e2a29eea752eb6f10daec805e5d4"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.24.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0"),
        .package(url: "https://github.com/apple/swift-configuration.git", from: "1.2.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.19.4"),
        .package(url: "https://github.com/apple/swift-openapi-generator.git", from: "1.2.0"),
        .package(url: "https://github.com/apple/swift-openapi-runtime.git", from: "1.0.0"),
        .package(url: "https://github.com/swift-server/swift-openapi-vapor.git", from: "1.0.0"),
        .package(url: "https://github.com/swift-otel/swift-otel.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-metrics.git", from: "2.0.0"),
        .package(url: "https://github.com/apple/swift-distributed-tracing.git", from: "1.4.0"),
        .package(url: "https://github.com/valkey-io/valkey-swift.git", from: "1.7.0"),
        .package(url: "https://github.com/grpc/grpc-swift-2.git", from: "2.0.0"),
        .package(url: "https://github.com/grpc/grpc-swift-nio-transport.git", from: "2.0.0"),
        .package(url: "https://github.com/grpc/grpc-swift-protobuf.git", from: "2.0.0"),
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.28.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.15.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.1"),
        .package(url: "https://github.com/soto-project/soto.git", from: "7.0.0"),
        .package(url: "https://github.com/soto-project/soto-core.git", from: "7.14.0"),
        .package(url: "https://github.com/samcat116/swift-cedar.git", from: "0.2.0"),
        .package(url: "https://github.com/vapor/sql-kit.git", from: "3.36.0"),
        .package(url: "https://github.com/vapor/postgres-nio.git", from: "1.33.0"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.11.0"),
    ],
    targets: [
        // Generated OpenAPI vocabulary is independent from Vapor and the App
        // executable. Keeping it in a sibling module lets clients and tests
        // compile against the contract without rebuilding server handlers.
        .target(
            name: "StratoAPITypes",
            dependencies: [
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime")
            ],
            path: "Sources/StratoAPITypes",
            swiftSettings: swiftSettings,
            plugins: [
                .plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator")
            ]
        ),
        // SPIRE Server registration API client (join tokens + registration
        // entries). A separate library target so tests can exercise it against
        // an in-process gRPC server and so the generated protobuf code stays
        // out of the App target.
        .target(
            name: "SPIREServerAPI",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2Posix", package: "grpc-swift-nio-transport"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "SPIFFEVerification", package: "shared"),
                .product(name: "SPIFFEKit", package: "shared"),
            ],
            exclude: ["Generated/README.md", "Generated/proto"],
            swiftSettings: swiftSettings
        ),
        // The control plane's code is a library so AppTestSupport (a regular
        // target) can import it: SwiftPM's default build system from 6.4 on
        // refuses to expose an executable target's module to a non-test
        // target. `Run` only holds @main; the product keeps the name `App` so
        // `--product App`, the ./App binary, and the strato_App resource
        // bundle are unchanged.
        .target(
            name: "App",
            dependencies: [
                .target(name: "StratoAPITypes"),
                .target(name: "SPIREServerAPI"),
                .product(name: "StratoShared", package: "shared"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                .product(name: "SPIFFEKit", package: "shared"),
                .product(name: "Fluent", package: "fluent"),
                .product(name: "FluentPostgresDriver", package: "fluent-postgres-driver"),
                .product(name: "Vapor", package: "vapor"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "PostgresNIO", package: "postgres-nio"),
                .product(name: "SQLKit", package: "sql-kit"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
                .product(name: "WebAuthn", package: "webauthn-swift"),
                .product(name: "SwiftSCIM", package: "swift-scim"),
                .product(name: "JWT", package: "jwt"),
                .product(name: "SwiftSSF", package: "swift-ssf"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Configuration", package: "swift-configuration"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "OpenAPIVapor", package: "swift-openapi-vapor"),
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
                .product(name: "OTel", package: "swift-otel"),
                .product(name: "Metrics", package: "swift-metrics"),
                .product(name: "Tracing", package: "swift-distributed-tracing"),
                .product(name: "Valkey", package: "valkey-swift"),
                .product(name: "SotoS3", package: "soto"),
                .product(name: "SotoCore", package: "soto-core"),
                .product(name: "CedarPolicy", package: "swift-cedar"),
            ],
            resources: [
                // Ship the spec so the control plane can serve it at runtime
                // (GET /api/openapi.yaml). This is the same file the
                // swift-openapi-generator build plugin consumes; declaring it a
                // resource additionally copies it into the product bundle.
                .copy("openapi.yaml"),
                // The single fresh-install schema baseline (STR-234). Keeping
                // the reviewed SQL as a resource avoids compiling thousands of
                // lines of historical compatibility migrations.
                .copy("Migrations/CurrentSchema.sql"),
            ],
            swiftSettings: swiftSettings,
            plugins: [
                .plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator")
            ]
        ),
        // Fixtures shared by every test target: the Postgres template-clone
        // harness, `withApp`, and TestDataBuilder. A plain library target
        // rather than a test target, because a test target cannot be a
        // dependency of another one. It `@testable import`s App and re-exports
        // App's internal types at `package` visibility — legal because both
        // targets are in this package, and the reason the helpers are `package`
        // rather than `internal`.
        //
        // BaseTestCase deliberately did NOT move here: `package` classes cannot
        // be subclassed across module boundaries (that needs `open`, which its
        // stored properties of App-internal types rule out), so it lives in
        // AppIdentityTests alongside the suites that inherit from it.
        .executableTarget(
            name: "Run",
            dependencies: [.target(name: "App")],
            swiftSettings: swiftSettings
        ),
        .target(
            name: "AppTestSupport",
            dependencies: [
                .target(name: "App"),
                .product(name: "StratoShared", package: "shared"),
                .product(name: "VaporTesting", package: "vapor"),
                .product(name: "FluentPostgresDriver", package: "fluent-postgres-driver"),
                .product(name: "InMemoryTracing", package: "swift-distributed-tracing"),
                .product(name: "Tracing", package: "swift-distributed-tracing"),
                .product(name: "X509", package: "swift-certificates"),
            ],
            path: "Tests/AppTestSupport",
            swiftSettings: testSwiftSettings
        ),
        // The suite is split across five targets rather than one, because a
        // module's `-emit-module` job is single-threaded and re-runs whenever
        // any file in it changes: at 59k lines in one target it cost ~9.8s on
        // every test edit, which was the floor of the whole edit/test loop.
        // Smaller targets emit-module in parallel. Keep
        // them roughly balanced when adding suites; the split is by domain so
        // there is an obvious home for a new file.
        .testTarget(
            name: "AppIdentityTests",
            dependencies: [
                .target(name: "App"),
                .target(name: "SPIREServerAPI"),
                .target(name: "AppTestSupport"),
                .product(name: "VaporTesting", package: "vapor"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2Posix", package: "grpc-swift-nio-transport"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
            ],
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "AppIAMTests",
            dependencies: [
                .target(name: "App"),
                .target(name: "AppTestSupport"),
                .product(name: "StratoShared", package: "shared"),
                .product(name: "Fluent", package: "fluent"),
                .product(name: "Vapor", package: "vapor"),
                .product(name: "VaporTesting", package: "vapor"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "SQLKit", package: "sql-kit"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "MetricsTestKit", package: "swift-metrics"),
            ],
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "AppResourceTests",
            dependencies: [
                .target(name: "App"),
                .target(name: "AppTestSupport"),
                .product(name: "StratoShared", package: "shared"),
                .product(name: "Fluent", package: "fluent"),
                .product(name: "Vapor", package: "vapor"),
                .product(name: "VaporTesting", package: "vapor"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "SotoS3", package: "soto"),
                .product(name: "SQLKit", package: "sql-kit"),
                .product(name: "MetricsTestKit", package: "swift-metrics"),
            ],
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "AppNetworkTests",
            dependencies: [
                .target(name: "App"),
                .target(name: "AppTestSupport"),
                .product(name: "StratoShared", package: "shared"),
                .product(name: "Fluent", package: "fluent"),
                .product(name: "Vapor", package: "vapor"),
                .product(name: "VaporTesting", package: "vapor"),
                .product(name: "SQLKit", package: "sql-kit"),
            ],
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "AppPlatformTests",
            dependencies: [
                .target(name: "App"),
                .target(name: "AppTestSupport"),
                .product(name: "VaporTesting", package: "vapor"),
                .product(name: "FluentPostgresDriver", package: "fluent-postgres-driver"),
                .product(name: "MetricsTestKit", package: "swift-metrics"),
                .product(name: "InMemoryLogging", package: "swift-log"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Tracing", package: "swift-distributed-tracing"),
                // Mints the throwaway server certificate GuardedHTTPClientTests
                // uses to prove TLS is still verified against the hostname when
                // the connection is pinned to an address.
                .product(name: "X509", package: "swift-certificates"),
            ],
            swiftSettings: testSwiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)

var swiftSettings: [SwiftSetting] {
    [
        .enableUpcomingFeature("InferIsolatedConformances"),
        .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    ]
}

// VaporTesting's request/response closures are not yet compatible with
// NonisolatedNonsendingByDefault, so the test target only gets the
// non-behavioral feature.
var testSwiftSettings: [SwiftSetting] {
    [
        .enableUpcomingFeature("InferIsolatedConformances")
    ]
}

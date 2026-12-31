import Logging
import Testing

@testable import App

@Suite("Logging metadata")
struct LoggingMetadataTests {
    @Test("Control-plane base metadata uses stable canonical keys")
    func baseMetadata() {
        let metadata = ControlPlaneLoggingMetadata.base(
            serviceName: "strato-api",
            serviceInstanceID: "replica-284",
            environmentName: "production",
            serviceVersion: "v1.2.3")

        #expect(metadata["service.name"] == "strato-api")
        #expect(metadata["service.instance.id"] == "replica-284")
        #expect(metadata["service.version"] == "v1.2.3")
        #expect(metadata["deployment.environment.name"] == "production")
    }

    @Test("Empty base metadata overrides fall back to deployment defaults")
    func emptyOverridesFallBack() {
        let metadata = ControlPlaneLoggingMetadata.base(
            serviceName: "",
            serviceInstanceID: "replica-284",
            environmentName: "development",
            serviceVersion: "")

        #expect(metadata["service.name"] == "strato-control-plane")
        #expect(metadata["service.version"] == "dev")
    }
}

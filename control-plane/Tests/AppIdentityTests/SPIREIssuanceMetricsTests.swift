import Foundation
import Testing

@testable import App

/// Tests for the Prometheus issuance-metrics parsing: decoding the instant
/// vector samples and summing them into a whole SVID count without trapping on
/// the special (non-finite) values Prometheus can return.
@Suite("SPIRE Issuance Metrics Tests")
struct SPIREIssuanceMetricsTests {

    private func decodeSample(_ json: String) throws -> PrometheusSample {
        try JSONDecoder().decode(PrometheusSample.self, from: Data(json.utf8))
    }

    @Test("Decodes a normal instant-vector sample value")
    func decodesNumericSample() throws {
        let sample = try decodeSample(#"{"metric":{},"value":[1710000000,"1280.4"]}"#)
        #expect(sample.value == 1280.4)
    }

    @Test("Coerces NaN / Inf / -Inf samples to zero instead of trapping")
    func coercesNonFiniteSamples() throws {
        // Prometheus sends these as quoted strings; Double(_:) parses them to
        // non-finite values (not nil), which would trap in Int(_:) downstream.
        for raw in ["NaN", "Inf", "+Inf", "-Inf"] {
            let sample = try decodeSample(#"{"metric":{},"value":[0,"\#(raw)"]}"#)
            #expect(sample.value == 0, "expected \(raw) to coerce to 0")
        }
    }

    @Test("Sums samples to a whole count, and a total no Int can hold to zero")
    func sumsAndRounds() {
        // Int(_:) would trap on a non-finite value or one far beyond Int.max.
        for (samples, total) in [([12.6, 0.4], 13), ([], 0), ([.infinity], 0), ([1e30], 0)] as [([Double], Int)] {
            let sum = PrometheusIssuanceMetricsProvider.sumInstantVector(samples.map { PrometheusSample(value: $0) })
            #expect(sum == total, "\(samples)")
        }
    }

    @Test("Sanitizes credentials and path out of the Prometheus base URL")
    func sanitizesBaseURL() {
        #expect(
            PrometheusIssuanceMetricsProvider.sanitizedBaseURL("http://user:token@prometheus:9090/foo?x=1")
                == "http://prometheus:9090")
        #expect(
            PrometheusIssuanceMetricsProvider.sanitizedBaseURL("http://prometheus:9090") == "http://prometheus:9090")
        // Unparseable input reveals nothing.
        #expect(PrometheusIssuanceMetricsProvider.sanitizedBaseURL("not a url") == "<prometheus>")
    }

    @Test("Builds the Prometheus query URL, trimming a trailing slash")
    func buildsQueryURI() {
        let uri = PrometheusIssuanceMetricsProvider.queryURI(
            base: "http://prometheus:9090/", encodedQuery: "abc")
        #expect(uri?.string == "http://prometheus:9090/api/v1/query?query=abc")
    }
}

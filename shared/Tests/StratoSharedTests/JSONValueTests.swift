import Foundation
import Testing

@testable import StratoShared

@Suite("JSONValue Tests")
struct JSONValueTests {
    @Test("Preserves unknown, null, and mixed JSON values through Codable")
    func roundTripsEveryJSONKind() throws {
        let input = Data(
            #"{"known":"value","unknown":{"nested":true},"items":[null,1,2.5,"three",false]}"#.utf8)

        let decoded = try JSONDecoder().decode(JSONValue.self, from: input)
        #expect(decoded["known"]?.stringValue == "value")
        #expect(decoded["unknown"]?["nested"] == .bool(true))
        #expect(decoded["items"]?.arrayValue == [.null, .int(1), .double(2.5), .string("three"), .bool(false)])

        let encoded = try JSONEncoder().encode(decoded)
        #expect(try JSONDecoder().decode(JSONValue.self, from: encoded) == decoded)
    }

    @Test func nestedObjectRoundTrip() throws {
        struct Payload: Codable, Equatable {
            struct Inner: Codable, Equatable {
                let name: String
                let count: Int
                let enabled: Bool
            }
            let items: [Inner]
            let note: String?
        }
        let payload = Payload(
            items: [
                Payload.Inner(name: "first", count: 1, enabled: true),
                Payload.Inner(name: "second", count: 2, enabled: false),
            ],
            note: nil
        )
        let encoded = try WireProtocol.makeEncoder().encode(payload)
        let value = try WireProtocol.makeDecoder().decode(JSONValue.self, from: encoded)
        let decoded = try roundTrip(value).decode(as: Payload.self)
        #expect(decoded == payload)
    }
}

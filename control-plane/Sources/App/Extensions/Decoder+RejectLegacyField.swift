import Vapor

private struct LegacyFieldCodingKey: CodingKey {
    let stringValue: String

    init(stringValue: String) {
        self.stringValue = stringValue
    }

    let intValue: Int? = nil

    init?(intValue: Int) {
        nil
    }
}

extension Decoder {
    /// Fails decoding with `error` when the input still contains a removed field.
    func rejectLegacyField(
        _ key: String,
        throwing error: @autoclosure () -> any Error
    ) throws {
        let key = LegacyFieldCodingKey(stringValue: key)
        if try container(keyedBy: LegacyFieldCodingKey.self).contains(key) {
            throw error()
        }
    }

    /// Fails decoding when the input has a field that `Keys` doesn't list, for
    /// input where a misspelled field that is ignored grants more than was
    /// asked for.
    func rejectUnknownFields<Keys: CodingKey & CaseIterable>(besides _: Keys.Type) throws {
        let known = Set(Keys.allCases.map(\.stringValue))
        let unknown = try container(keyedBy: LegacyFieldCodingKey.self).allKeys.map(\.stringValue)
            .filter { !known.contains($0) }.sorted()
        guard unknown.isEmpty else {
            let names = unknown.map { "'\($0.prefix(64))'" }.joined(separator: ", ")
            let allowed = Keys.allCases.map(\.stringValue).joined(separator: ", ")
            throw Abort(.badRequest, reason: "Unknown field in the request: \(names). It can have: \(allowed)")
        }
    }
}

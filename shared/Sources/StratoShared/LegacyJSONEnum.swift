/// Single-value JSON coding for Protobuf enums stored or exposed as strings.
/// Each enum owns its historical spellings. Status values with a fallback and
/// fields with domain-specific errors supply their own decoder.
enum LegacyJSONEnum {
    static func decode<Value>(from decoder: any Decoder, using parse: (String) -> Value?) throws -> Value {
        let container = try decoder.singleValueContainer()
        guard let value = parse(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown enum value")
        }
        return value
    }

    static func encode(_ value: Any, as spelling: String, to encoder: any Encoder) throws {
        guard !spelling.isEmpty else {
            throw EncodingError.invalidValue(
                value, .init(codingPath: encoder.codingPath, debugDescription: "Unknown enum value"))
        }
        var container = encoder.singleValueContainer()
        try container.encode(spelling)
    }
}

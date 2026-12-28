/// Converts between Protobuf enums and legacy JSON strings, rejecting unknown values.
enum LegacyJSONEnum {
    static func decode<Value>(from decoder: any Decoder, using parse: (String) -> Value?) throws -> Value {
        let container = try decoder.singleValueContainer()
        guard let value = parse(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown enum value")
        }
        return value
    }

    static func encode<Value>(_ value: Value, as spelling: String, to encoder: any Encoder) throws {
        guard !spelling.isEmpty else {
            throw EncodingError.invalidValue(
                value, .init(codingPath: encoder.codingPath, debugDescription: "Unknown enum value"))
        }
        var container = encoder.singleValueContainer()
        try container.encode(spelling)
    }
}

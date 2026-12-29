import StratoAPIClient

/// A label as text: `team=payments`, or `team` for any value. In a key, `=` and `\\`
/// have a `\\` in front.
public enum PolicyLabel {
    public typealias Label = Components.Schemas.AccessPolicyLabel

    public static func parse(_ text: String) throws -> Label {
        var key = ""
        var value: String?
        var rest = text[...]
        while value == nil, let next = rest.popFirst() {
            if next == "=" {
                value = String(rest)
            } else if next == "\\", let escaped = rest.first, escaped == "=" || escaped == "\\" {
                key.append(escaped)
                rest = rest.dropFirst()
            } else {
                key.append(next)
            }
        }
        guard !key.isEmpty else {
            throw CLIError.config("'\(text)' is not a label. Write it like team=payments, or team for any value.")
        }
        return Label(key: key, value: value)
    }

    static func text(_ label: Label) -> String {
        let key = label.key.replacing("\\", with: "\\\\").replacing("=", with: "\\=")
        return label.value.map { "\(key)=\($0)" } ?? key
    }
}

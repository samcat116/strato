import Foundation

/// The settings in a text file with one `key = value` per line, in `[section]`s
/// if the file has any: systemd units, `helper.conf`, `qemu.conf` and the parts
/// of other files that look like that. Everything else in the file is skipped.
struct HostSettingsText: Equatable, Sendable {
    struct Setting: Hashable, Sendable {
        let section: String
        let key: String
        /// As written, with its quotes.
        let value: String
    }

    let settings: [Setting]

    init(_ text: String) {
        var settings: [Setting] = []
        var section = ""
        // systemd continues a line that ends in a backslash.
        for line in text.replacingOccurrences(of: "\\\n", with: " ").split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !["#", ";", "//"].contains(where: line.hasPrefix) else { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast())
            } else if let equals = line.firstIndex(of: "=") {
                settings.append(
                    Setting(
                        section: section, key: line[..<equals].trimmingCharacters(in: .whitespaces),
                        value: line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)))
            }
        }
        self.settings = settings
    }

    /// The last value of `key`, which is the one that counts, without quotes.
    func value(of key: String) -> String? {
        settings.last { $0.key == key }.map { $0.value.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
    }

    /// The settings of `wanted` that aren't here. An operator's own value for a
    /// setting counts as having it.
    ///
    /// - Parameters:
    ///   - lists: Keys whose values are words, of which each one counts.
    ///   - outdated: Values from earlier releases, by key. They count as missing.
    func missing(
        from wanted: HostSettingsText, lists: Set<String> = [], outdated: [String: Set<String>] = [:]
    ) -> [Setting] {
        wanted.settings.compactMap { setting in
            let present = settings.filter { $0.section == setting.section && $0.key == setting.key }.map(\.value)
            if lists.contains(setting.key) {
                let words = Set(present.flatMap { $0.split(separator: " ") })
                let missing = setting.value.split(separator: " ").filter { !words.contains($0) }
                guard !missing.isEmpty else { return nil }
                return Setting(section: setting.section, key: setting.key, value: missing.joined(separator: " "))
            }
            guard let last = present.last else { return setting }
            return outdated[setting.key]?.contains(last) == true ? setting : nil
        }
    }
}

// Changes to such a file. They keep everything else in it, with its comments.
extension HostSettingsText {
    /// `text` with `settings` added to their sections, as a unit file or another
    /// file like it has them.
    ///
    /// - Parameters:
    ///   - separator: What goes between a key and its value.
    ///   - outdated: Values from earlier releases, by key. They are replaced.
    static func adding(
        _ settings: [Setting], to text: String, separator: String = "=", outdated: [String: Set<String>] = [:]
    ) -> String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for setting in settings {
            let line = "\(setting.key)\(separator)\(setting.value)"
            if let old = outdated[setting.key],
                let index = lines.lastIndex(where: { assignment($0).map { $0.key == setting.key } ?? false }),
                let value = assignment(lines[index])?.value, old.contains(value)
            {
                lines[index] = line
                continue
            }
            var start = 0
            if !setting.section.isEmpty {
                guard let header = lines.lastIndex(where: { $0.trimmed == "[\(setting.section)]" }) else {
                    while lines.last?.trimmed == "" { lines.removeLast() }
                    lines += ["", "[\(setting.section)]", line, ""]
                    continue
                }
                start = header + 1
            }
            let end = lines[start...].firstIndex { $0.trimmed.hasPrefix("[") && $0.trimmed.hasSuffix("]") }
            // After the section's last line, and not after the empty ones that follow it.
            let last = lines[start..<(end ?? lines.count)].lastIndex { $0.trimmed != "" }
            lines.insert(line, at: last.map { $0 + 1 } ?? start)
        }
        if lines.last != "" { lines.append("") }
        return lines.joined(separator: "\n")
    }

    /// `text` with exactly one line for `key`, where its first one was, or at the
    /// end. For files in which the last line for a key counts.
    static func setting(_ key: String, to value: String, in text: String) -> String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let line = "\(key) = \(value)"
        guard let first = lines.firstIndex(where: { assignment($0)?.key == key }) else {
            if lines.last == "" { lines.removeLast() }
            return (lines + [line, ""]).joined(separator: "\n")
        }
        lines[first] = line
        let rest = lines[(first + 1)...].filter { assignment($0)?.key != key }
        return (lines[...first] + rest).joined(separator: "\n")
    }

    private static func assignment(_ line: String) -> (key: String, value: String)? {
        let line = line.trimmed
        guard !["#", ";", "//"].contains(where: line.hasPrefix), let equals = line.firstIndex(of: "=") else {
            return nil
        }
        return (String(line[..<equals]).trimmed, String(line[line.index(after: equals)...]).trimmed)
    }
}

extension String {
    fileprivate var trimmed: String { trimmingCharacters(in: .whitespaces) }
}

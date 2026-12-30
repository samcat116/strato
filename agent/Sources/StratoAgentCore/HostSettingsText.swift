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

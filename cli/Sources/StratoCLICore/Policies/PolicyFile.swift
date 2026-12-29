import Foundation
import StratoAPIClient
import Yams

/// A policy as a YAML file (#2040), with the fields that the web interface shows
/// under "File":
///
///     name: billing-viewers
///     allow:
///       - viewer
///       - vm:restart
///     who:
///       - vm: billing/web-1
///       - group: Payments
///     where:
///       - project: billing
///
/// Who can also be `label: team=payments`, everyone who carries it. A place can say
/// `label:` and `same-label:` next to its name, for only some of what is there. A
/// block says with `unlabeled:` what it does with what lacks the label.
public enum PolicyFile {
    public typealias Policy = Components.Schemas.AccessPolicyFile

    /// What is wrong with a file, for whoever wrote it.
    struct Problem: Error {
        let reason: String
    }

    private static let fields: Set = [
        "name", "description", "allow", "block", "who", "except", "where", "unlabeled", "until", "when",
    ]

    // MARK: - Reading

    /// - Throws: `Problem`.
    static func parse(_ text: String) throws -> Policy {
        let root: Node?
        do {
            root = try Yams.compose(yaml: text)
        } catch let error as YamlError {
            throw Problem(reason: sentence(error))
        }
        guard let mapping = root?.mapping else {
            throw Problem(reason: "A policy file has fields such as name, allow, who and where.")
        }
        var values: [String: Node] = [:]
        for (key, value) in mapping {
            guard let name = key.scalar?.string, fields.contains(name) else {
                throw Problem(reason: "\(line(key))\"\(key.scalar?.string ?? "?")\" isn't a field of a policy.")
            }
            values[name] = isEmpty(value) ? nil : value
        }
        guard !(mapping["allow"] != nil && mapping["block"] != nil) else {
            throw Problem(reason: "A policy allows or blocks. Use a second file for the other.")
        }
        let blocks = mapping["block"] != nil
        let everyone = values["who"]?.scalar?.string == "everyone"
        guard blocks || !everyone else { throw Problem(reason: "Only a block can be for \"everyone\".") }
        guard blocks || values["except"] == nil else { throw Problem(reason: "Only a block can have \"except\".") }
        guard let name = try string(values, "name") else { throw Problem(reason: "The policy needs a \"name\".") }
        let permissions = try permissions(values, blocks ? "block" : "allow")
        let places = try references(values, "where", takesLabels: true)
        let unlabeled = try unlabeled(values, isNeeded: blocks && places.contains(where: \.isNarrowed))
        return Policy(
            name: name, description: try string(values, "description"), effect: blocks ? .block : .allow,
            permissions: permissions, everyone: everyone ? true : nil,
            who: everyone ? nil : try references(values, "who").map(\.name),
            except: values["except"] == nil ? nil : try references(values, "except").map(\.name),
            _where: places.map(\.payload), unlabeled: unlabeled, until: try string(values, "until").map(end),
            when: try string(values, "when"))
    }

    private static func isEmpty(_ node: Node) -> Bool {
        guard let scalar = node.scalar else { return false }
        return scalar.style == .plain && ["", "~", "null"].contains(scalar.string)
    }

    /// Text as it is written: a name such as 2027 is a number only to YAML.
    private static func string(_ values: [String: Node], _ key: String) throws -> String? {
        guard let node = values[key] else { return nil }
        guard let scalar = node.scalar else { throw Problem(reason: "\(line(node))\"\(key)\" must be text.") }
        return scalar.string
    }

    private static func permissions(_ values: [String: Node], _ key: String) throws -> [String] {
        guard let node = values[key] else { throw Problem(reason: "\"\(key)\" needs at least one permission.") }
        return try (node.sequence.map(Array.init) ?? [node]).map { item in
            // `- vm: restart` is a field to YAML. People mean `vm:restart`.
            guard let scalar = item.scalar, !isEmpty(item) else {
                throw Problem(
                    reason: "\(line(item))\"\(key)\" takes permissions such as vm:restart, "
                        + "without a space after the colon.")
            }
            return scalar.string
        }
    }

    /// Someone or somewhere, as `type/name`. A place can have labels too.
    private struct Reference {
        var name: String
        var labels: [String] = []
        var sameLabels: [String] = []

        var isNarrowed: Bool { !labels.isEmpty || !sameLabels.isEmpty }

        var payload: Components.Schemas.AccessPolicyFileWhere {
            guard isNarrowed else { return .case1(name) }
            return .AccessPolicyFilePlace(
                .init(
                    place: name, labels: labels.isEmpty ? nil : labels,
                    sameLabels: sameLabels.isEmpty ? nil : sameLabels))
        }
    }

    private static func unlabeled(
        _ values: [String: Node], isNeeded: Bool
    ) throws -> Policy.UnlabeledPayload? {
        guard let text = try string(values, "unlabeled") else {
            guard !isNeeded else {
                throw Problem(
                    reason: "Add \"unlabeled: block\" or \"unlabeled: allow\" to say what happens to resources "
                        + "without the label.")
            }
            return nil
        }
        guard isNeeded else {
            throw Problem(reason: "\"unlabeled\" is only for a block with a label in \"where\".")
        }
        guard let value = Policy.UnlabeledPayload(rawValue: text) else {
            throw Problem(reason: "\"unlabeled\" is block or allow.")
        }
        return value
    }

    private static func labels(_ node: Node?, _ key: String) throws -> [String] {
        guard let node, !isEmpty(node) else { return [] }
        return try (node.sequence.map(Array.init) ?? [node]).map { item in
            guard let text = item.scalar?.string, !text.isEmpty else {
                throw Problem(
                    reason: "\(line(item))\"\(key)\" takes a label such as team=payments, or a list of them.")
            }
            return text
        }
    }

    private static func references(
        _ values: [String: Node], _ key: String, takesLabels: Bool = false
    ) throws -> [Reference] {
        guard let node = values[key] else { throw Problem(reason: "The policy needs \"\(key)\".") }
        func problem(_ node: Node) -> Problem {
            Problem(
                reason: "\(line(node))\"\(key)\" takes a list of names with their type, such as \"- project: billing\"."
            )
        }
        guard let items = node.sequence else { throw problem(node) }
        return try items.map { item in
            guard let fields = item.mapping else { throw problem(item) }
            let named = fields.filter { field in
                !(takesLabels && ["label", "same-label"].contains(field.key.scalar?.string ?? ""))
            }
            guard named.count == 1, let (type, path) = named.first.map({ ($0.key, $0.value) }),
                let type = type.scalar?.string, let name = path.scalar?.string, !name.isEmpty
            else { throw problem(item) }
            guard takesLabels else { return Reference(name: "\(type)/\(name)") }
            return Reference(
                name: "\(type)/\(name)", labels: try labels(fields["label"], "label"),
                sameLabels: try labels(fields["same-label"], "same-label"))
        }
    }

    /// A day counts in full, in UTC so that a file means the same to everyone.
    private static func end(_ text: String) throws -> Date {
        if let day = try? Date(text, strategy: day), day.formatted(Self.day) == text {
            return day.addingTimeInterval(86400)
        }
        guard let time = try? Date(text, strategy: .iso8601) else {
            throw Problem(
                reason: "\"until\" must be a day such as 2027-01-31 or a time such as 2027-01-31T18:00:00Z.")
        }
        return time
    }

    private static let day = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()

    private static func line(_ node: Node) -> String {
        node.mark.map { "Line \($0.line): " } ?? ""
    }

    private static func sentence(_ error: YamlError) -> String {
        switch error {
        case .scanner(_, let problem, let mark, _), .parser(_, let problem, let mark, _),
            .composer(_, let problem, let mark, _):
            "Line \(mark.line): \(problem)."
        case .duplicatedKeysInMapping(let duplicates, let context):
            "Line \(context.mark.line): \"\(duplicates.joined(separator: "\", \""))\" "
                + "is there twice."
        default: "\(error)"
        }
    }

    // MARK: - Writing

    public static func text(_ policy: Policy) throws -> String {
        var fields: [(Node, Node)] = [("name", scalar(policy.name))]
        if let description = policy.description, !description.isEmpty {
            fields.append(("description", scalar(description)))
        }
        fields.append((Node(policy.effect.rawValue), Node(policy.permissions.map(scalar))))
        fields.append(("who", policy.everyone == true ? "everyone" : names(policy.who ?? [])))
        if let except = policy.except, !except.isEmpty { fields.append(("except", names(except))) }
        fields.append(("where", Node(policy._where.map(place))))
        if let unlabeled = policy.unlabeled { fields.append(("unlabeled", Node(unlabeled.rawValue))) }
        if let until = policy.until { fields.append(("until", Node(dayOrTime(until)))) }
        if let condition = policy.when { fields.append(("when", scalar(condition))) }
        return try Yams.serialize(node: Node(fields), width: -1, allowUnicode: true)
    }

    private static func names(_ references: [String]) -> Node { Node(references.map { Node([name($0)]) }) }

    private static func name(_ reference: String) -> (Node, Node) {
        let parts = reference.split(separator: "/", maxSplits: 1).map(String.init)
        return (Node(parts[0]), scalar(parts.count == 2 ? parts[1] : ""))
    }

    private static func place(_ place: Components.Schemas.AccessPolicyFileWhere) -> Node {
        func oneOrMore(_ key: String, _ texts: [String]?) -> [(Node, Node)] {
            guard let texts, let first = texts.first else { return [] }
            return [(Node(key), texts.count == 1 ? scalar(first) : Node(texts.map(scalar)))]
        }
        return switch place {
        case .case1(let reference): Node([name(reference)])
        case .AccessPolicyFilePlace(let place):
            Node(
                [name(place.place)] + oneOrMore("label", place.labels) + oneOrMore("same-label", place.sameLabels))
        }
    }

    /// Quoted when YAML would read it as something other than text, for other
    /// tools that read these files.
    private static func scalar(_ text: String) -> Node {
        if text.contains("\n") { return Node(text, Tag(.implicit), .literal) }
        let plain = Node(text)
        return Resolver.default.resolveTag(of: plain) == .str ? plain : Node(text, Tag(.implicit), .doubleQuoted)
    }

    /// An end at midnight UTC is what a bare day means, so it is written as one.
    private static func dayOrTime(_ end: Date) -> String {
        end.timeIntervalSince1970.truncatingRemainder(dividingBy: 86400) == 0
            ? end.addingTimeInterval(-1).formatted(day) : end.formatted(.iso8601)
    }
}

/// A folder of policy files, one policy in each.
public enum PolicyFolder {
    /// Every policy in the folder and the folders in it.
    ///
    /// A missing or empty folder is an error, so that a wrong path can't ask for
    /// every policy to be removed.
    public static func read(_ folder: URL) throws -> [PolicyFile.Policy] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) else {
            throw CLIError.config("There is no folder '\(folder.path)'.")
        }
        guard isDirectory.boolValue else {
            throw CLIError.config(
                "'\(folder.path)' is a file. Pass the folder, because a policy without a file is removed.")
        }
        let paths = try files(in: folder)
        guard !paths.isEmpty else {
            throw CLIError.config("There are no .yaml files in '\(folder.path)'. Nothing was changed.")
        }

        var problems: [String] = []
        var policies: [PolicyFile.Policy] = []
        var sources: [String: String] = [:]
        for path in paths {
            do {
                let policy = try PolicyFile.parse(
                    String(contentsOf: folder.appendingPathComponent(path), encoding: .utf8))
                if let first = sources[policy.name] {
                    problems.append("\(path): The policy '\(policy.name)' is also in \(first).")
                }
                sources[policy.name] = path
                policies.append(policy)
            } catch let problem as PolicyFile.Problem {
                problems.append("\(path): \(problem.reason)")
            } catch {
                problems.append("\(path): The file can't be read as text.")
            }
        }
        guard problems.isEmpty else { throw CLIError.config(problems.joined(separator: "\n")) }
        return policies
    }

    /// Paths within the folder, without hidden files and folders.
    private static func files(in folder: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { path in
            [".yaml", ".yml"].contains(where: path.hasSuffix)
                && !path.split(separator: "/").contains { $0.hasPrefix(".") }
        }
        .sorted()
    }

    /// The name of the set that a folder is, unless `--set` gives another.
    public static func setName(of folder: URL) throws -> String {
        let name = folder.standardizedFileURL.lastPathComponent
        guard !name.isEmpty, name != "/" else {
            throw CLIError.config("Pass --set with a name for these files.")
        }
        return name
    }

    /// Writes one file for each policy.
    ///
    /// - Returns: the paths of the files that are new or changed.
    public static func write(
        _ policies: [PolicyFile.Policy], to folder: URL, replacing: Bool
    ) throws -> [String] {
        let files = try policies.map {
            (url: folder.appendingPathComponent("\($0.name).yaml"), text: try PolicyFile.text($0))
        }
        let changed = files.filter { (try? String(contentsOf: $0.url, encoding: .utf8)) != $0.text }
        let taken = changed.filter { FileManager.default.fileExists(atPath: $0.url.path) }
        guard replacing || taken.isEmpty else {
            throw CLIError.config(
                "These files exist and say something else. Pass --force to replace them: "
                    + taken.map(\.url.lastPathComponent).joined(separator: ", "))
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in changed { try file.text.write(to: file.url, atomically: true, encoding: .utf8) }
        return changed.map(\.url.path)
    }
}

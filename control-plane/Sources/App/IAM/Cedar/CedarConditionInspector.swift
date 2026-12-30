import CedarPolicy
import Foundation
import StratoShared
import Vapor

/// Why the text of a condition isn't usable. Every case is a `400`.
enum CedarConditionError: Error, AbortError, Equatable {
    case unparseable(String)
    case noncanonicalUUID(String)

    var status: HTTPResponseStatus { .badRequest }

    var reason: String {
        switch self {
        case .unparseable(let detail):
            return "The text is not a single Cedar expression: \(detail)"
        case .noncanonicalUUID(let id):
            return "Cedar entity UUIDs must be lowercase. Use '\(id.lowercased())' instead of '\(id)'."
        }
    }
}

/// Reads the conditions of policies, off the tree that Cedar parses them to
/// rather than off their text, so that a condition can't say one thing to the
/// evaluator and another here.
enum CedarConditionInspector {

    /// Checks a policy that is about to be written with the condition in it.
    static func validate(_ policy: CedarPolicySource) throws {
        try visitEntities(.object(try parse(policy.text, policyID: policy.id))) { _, id in
            if UUID(uuidString: id) != nil, id != id.lowercased() {
                throw CedarConditionError.noncanonicalUUID(id)
            }
        }
    }

    /// The label keys that a condition reads off a resource or off the labels a
    /// request asks for: the ones to lock, so that nobody relabels their way around
    /// it (#1842). A key that the text works out rather than names isn't found.
    static func labelKeys(in condition: String) throws -> Set<String> {
        // These names have no other spelling, so without one there is nothing to parse.
        guard condition.contains("hasTag") || condition.contains("getTag") else { return [] }
        var keys: Set<String> = []
        func collect(_ value: JSONValue) {
            if let items = value.arrayValue { items.forEach(collect) }
            guard let fields = value.objectValue else { return }
            for (name, field) in fields {
                collect(field)
                guard name == "hasTag" || name == "getTag", let call = field.objectValue,
                    call["left"]?.objectValue?["Var"]?.stringValue != "principal",
                    let key = call["right"]?.objectValue?["Value"]?.stringValue
                else { continue }
                keys.insert(key)
            }
        }
        collect(.object(try parse(condition: condition)))
        return keys
    }

    /// Whether a condition reads an attribute, or asks for it with `has`, on anything.
    static func reads(attribute: String, in condition: String) throws -> Bool {
        func found(_ value: JSONValue) -> Bool {
            if let items = value.arrayValue { return items.contains(where: found) }
            guard let fields = value.objectValue else { return false }
            return fields.contains { name, field in
                (name == "." || name == "has") && field.objectValue?["attr"]?.stringValue == attribute || found(field)
            }
        }
        return found(.object(try parse(condition: condition)))
    }

    /// The resources that a condition names.
    static func referencedNodes(in condition: String) throws -> Set<IAMNode> {
        var nodes = Set<IAMNode>()
        visitEntities(.object(try parse(condition: condition))) { type, id in
            if let nodeType = CedarEntityType(rawValue: type)?.nodeType, let uuid = UUID(uuidString: id) {
                nodes.insert(IAMNode(type: nodeType, id: uuid))
            }
        }
        return nodes
    }

    /// The actions that a parsed policy speaks of by name, wherever it does.
    static func namedActions(in policy: CedarPolicy.Policy) throws -> Set<String> {
        var actions = Set<String>()
        visitEntities(try JSONDecoder().decode(JSONValue.self, from: Data(policy.toJSON().utf8))) { type, id in
            if type == "Action" { actions.insert(id) }
        }
        return actions
    }

    // MARK: - Parsing

    private static func parse(condition: String) throws -> [String: JSONValue] {
        try parse("permit (principal, action, resource) when {\n\(condition)\n};", policyID: "condition")
    }

    /// The policy in Cedar's JSON format. Text holding more than one policy fails.
    private static func parse(_ text: String, policyID: String) throws -> [String: JSONValue] {
        do {
            let json = try CedarPolicy.Policy(text, id: policyID).toJSON()
            guard let tree = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)).objectValue else {
                throw CedarConditionError.unparseable("the policy did not render as a JSON object")
            }
            return tree
        } catch let error as CedarConditionError {
            throw error
        } catch {
            throw CedarConditionError.unparseable("\(error)")
        }
    }

    /// Scope entities, action lists and entity values inside expressions all
    /// contain the same type/id pair. Visit the parsed tree so escaped strings
    /// are decoded and comments, annotations and ordinary strings stay inert.
    private static func visitEntities(
        _ value: JSONValue, entity: Bool = false, _ visit: (String, String) throws -> Void
    ) rethrows {
        switch value {
        case .object(let object):
            if entity, let type = object["type"]?.stringValue, let id = object["id"]?.stringValue {
                try visit(type, id)
                return
            }
            for (key, child) in object {
                let isEntity = key == "entity" || key == "entities" || key == "__entity"
                try visitEntities(child, entity: isEntity, visit)
            }
        case .array(let array):
            for child in array { try visitEntities(child, entity: entity, visit) }
        default:
            break
        }
    }
}

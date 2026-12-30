import SwiftSCIM

/// The attributes that Strato keeps, for `/Schemas` (RFC 7643, section 7). Anything else
/// that an identity provider sends is ignored.
enum SCIMSchemas {
    static let all = [user, group]

    private static let user = SCIMSchema(
        id: UserSCIMHandler.schemaURI,
        name: "User",
        description: "Someone who signs in to Strato",
        attributes: [
            text("userName", "What the person signs in with", required: true, uniqueness: "server"),
            text("displayName", "The name that Strato shows"),
            SCIMSchemaAttribute(
                name: "name", type: "complex", multiValued: false,
                description: "The parts of the name. Strato shows them if there is no displayName",
                required: false, mutability: "readWrite", returned: "default", uniqueness: "none",
                subAttributes: [
                    text("formatted", "The full name"),
                    text("familyName", "The family name"),
                    text("givenName", "The given name"),
                    text("middleName", "The middle names"),
                    text("honorificPrefix", "A title before the name"),
                    text("honorificSuffix", "A title after the name"),
                ]),
            SCIMSchemaAttribute(
                name: "active", type: "boolean", multiValued: false,
                description: "Whether the person can sign in. Switching it off also ends their sessions",
                required: false, mutability: "readWrite", returned: "default"),
            SCIMSchemaAttribute(
                name: "emails", type: "complex", multiValued: true,
                description: "Strato keeps one address: the primary one, or the first",
                required: false, mutability: "readWrite", returned: "default", uniqueness: "server",
                subAttributes: [
                    text("value", "The address", required: true, uniqueness: "server"),
                    text("type", "What the address is for, such as work", caseExact: false),
                    SCIMSchemaAttribute(
                        name: "primary", type: "boolean", multiValued: false,
                        description: "Always true, because there is one address",
                        required: false, mutability: "readWrite", returned: "default"),
                ]),
        ])

    private static let group = SCIMSchema(
        id: GroupSCIMHandler.schemaURI,
        name: "Group",
        description: "A group of people in the organization",
        attributes: [
            text("displayName", "The group's name", required: true, uniqueness: "server"),
            SCIMSchemaAttribute(
                name: "members", type: "complex", multiValued: true,
                description: "The people in the group. They have to be in the organization",
                required: false, mutability: "readWrite", returned: "default",
                subAttributes: [
                    text("value", "The person's id", mutability: "immutable"),
                    SCIMSchemaAttribute(
                        name: "$ref", type: "reference", multiValued: false, description: "The person's address",
                        required: false, caseExact: true, mutability: "readOnly", returned: "default",
                        uniqueness: "none", referenceTypes: ["User"]),
                    text("display", "The person's name", mutability: "readOnly"),
                    text("type", "Always User", mutability: "readOnly"),
                ]),
        ])

    /// `eq` and sorting tell upper and lower case apart, which is what `caseExact` tells a
    /// client. Searches for a part of the text (`co`, `sw`, `ew`) find both on purpose.
    private static func text(
        _ name: String, _ description: String, required: Bool = false, mutability: String = "readWrite",
        uniqueness: String = "none", caseExact: Bool = true
    ) -> SCIMSchemaAttribute {
        SCIMSchemaAttribute(
            name: name, type: "string", multiValued: false, description: description, required: required,
            caseExact: caseExact, mutability: mutability, returned: "default", uniqueness: uniqueness)
    }
}

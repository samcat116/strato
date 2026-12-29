import Foundation
import StratoAPIClient
import Testing

@testable import StratoCLICore

/// Policies as files (#2040).
@Suite("Policy files")
struct PolicyFileTests {
    private static let viewers = """
        name: billing-viewers
        allow:
          - viewer
          - vm:restart
        who:
          - vm: billing/web-1
          - group: Payments
        where:
          - project: billing
        """

    private func date(_ text: String) throws -> Date { try Date(text, strategy: .iso8601) }

    @Test("A file says what the API takes")
    func reading() throws {
        #expect(
            try PolicyFile.parse(Self.viewers)
                == .init(
                    name: "billing-viewers", effect: .allow, permissions: ["viewer", "vm:restart"],
                    who: ["vm/billing/web-1", "group/Payments"], _where: ["project/billing"]))

        let block = try PolicyFile.parse(
            """
            name: 2027
            description: >-
              Nobody deletes
              in production
            block: "vm:*"
            who: everyone
            except: [{group: Platform}]
            where:
            - folder: Production
            until: 2027-01-31
            when: |
              !(resource.hasTag("class") &&
                resource.getTag("class").contains("scratch"))
            """)
        #expect(
            try block
                == .init(
                    name: "2027", description: "Nobody deletes in production", effect: .block, permissions: ["vm:*"],
                    everyone: true, except: ["group/Platform"], _where: ["folder/Production"],
                    until: date("2027-02-01T00:00:00Z"),
                    when: """
                        !(resource.hasTag("class") &&
                          resource.getTag("class").contains("scratch"))
                        """))
    }

    @Test("Labels stand for who carries them, and narrow a place")
    func labels() throws {
        let text = """
            name: restricted
            block:
            - vm:exec
            who:
            - label: team=payments
            - group: Interns
            except:
            - label: on-call
            where:
            - folder: Production
              label: class=restricted
              same-label: team
            - folder: Production
              label:
              - class=secret
              - audited
            - project: billing
            unlabeled: allow

            """
        let policy = try PolicyFile.parse(text)
        #expect(
            policy
                == .init(
                    name: "restricted", effect: .block, permissions: ["vm:exec"],
                    who: ["label/team=payments", "group/Interns"], except: ["label/on-call"],
                    _where: [
                        .AccessPolicyFilePlace(
                            .init(place: "folder/Production", labels: ["class=restricted"], sameLabels: ["team"])),
                        .AccessPolicyFilePlace(.init(place: "folder/Production", labels: ["class=secret", "audited"])),
                        "project/billing",
                    ], unlabeled: .allow))
        let written = try PolicyFile.text(policy)
        #expect(written == text)
    }

    @Test("What is written reads as the same policy")
    func writing() throws {
        let policies: [PolicyFile.Policy] = try [
            PolicyFile.parse(Self.viewers),
            .init(
                name: "2027", description: "yes", effect: .block, permissions: ["*", "vm:*"], everyone: true,
                except: ["user/bob@example.com", "group/#1: Ops"],
                _where: ["organization/Acme \"West\"", "project/007"],
                until: date("2027-02-01T00:00:00Z"), when: "a &&\n  b"),
            .init(
                name: "one", effect: .allow, permissions: ["vm:read"], who: ["group/null"], _where: ["vm/a/b/c"],
                until: date("2027-02-01T18:30:00Z")),
        ]
        for policy in policies {
            #expect(try PolicyFile.parse(PolicyFile.text(policy)) == policy, "\(policy.name)")
        }
        let text = try PolicyFile.text(policies[1])
        #expect(
            text.contains("name: \"2027\"") && text.contains("until: 2027-01-31\n") && text.contains("who: everyone"))
    }

    @Test(
        "A file that can't be a policy says why",
        arguments: [
            ("", "has fields such as name"),
            ("name: a\nalow: [viewer]", "Line 2: \"alow\" isn't a field"),
            ("name: a\nallow: [viewer]\nblock: [viewer]", "Use a second file"),
            ("name: a\nallow:\n- vm: restart", "Line 3: \"allow\" takes permissions such as vm:restart"),
            ("name: a\nallow: [viewer]\nwho: everyone", "Only a block can be for"),
            ("name: a\nallow: [viewer]\nwho: [bob]\nwhere: []", "takes a list of names with their type"),
            ("name: a\nallow: [viewer]\nwho:\n- user: bob\nexcept:\n- user: eve", "Only a block can have"),
            ("name: a\nallow: [viewer]\nwho:\n- user: bob\nwhere:", "needs \"where\""),
            ("allow: [viewer]", "needs a \"name\""),
            ("name: a\nname: b\nallow: [viewer]", "is there twice"),
            ("name: a\nblock: [x]\nwho: everyone\nwhere: [{org: a}]\nuntil: soon", "must be a day such as"),
            ("name: a\nblock: [x]\nwho: everyone\nwhere: [{org: a}]\nuntil: 2027-02-30T18:00:00Z", "must be a day"),
            ("name: a\nblock: [x]\nwho: everyone\nwhere:\n- org: a\n  label: x", "Add \"unlabeled: block\""),
            (
                "name: a\nblock: [x]\nwho: everyone\nwhere: [{org: a}]\nunlabeled: block",
                "only for a block with a label"
            ),
            ("name: a\nallow: [x]\nwho: [{user: b, label: x}]\nwhere: [{org: a}]", "list of names with their type"),
            ("name: a\nallow: [x]\nwho: [{user: b}]\nwhere:\n- org: a\n  label: {x: y}", "takes a label such as"),
            ("name: a\n  allow: [", "Line 2"),
            ("name: a\n---\nname: b", "Line"),
        ])
    func problems(text: String, reason: String) {
        let problem = #expect(throws: PolicyFile.Problem.self) { try PolicyFile.parse(text) }
        #expect(problem?.reason.contains(reason) == true, "\(problem?.reason ?? "")")
    }

    @Test("A folder is read whole, and a wrong one asks for nothing")
    func folders() throws {
        try withTemporaryDirectory { directory in
            let folder = directory.appendingPathComponent("access")
            #expect(throws: CLIError.self) { try PolicyFolder.read(folder) }
            let team = folder.appendingPathComponent("team")
            try FileManager.default.createDirectory(at: team, withIntermediateDirectories: true)
            let hidden = folder.appendingPathComponent(".git")
            try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
            try "x".write(to: hidden.appendingPathComponent("a.yaml"), atomically: true, encoding: .utf8)
            try "x".write(to: folder.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            #expect(throws: CLIError.self) { try PolicyFolder.read(folder) }

            let first = folder.appendingPathComponent("a.yaml")
            try Self.viewers.write(to: first, atomically: true, encoding: .utf8)
            #expect(throws: CLIError.self) { try PolicyFolder.read(first) }
            let second = team.appendingPathComponent("b.yml")
            try Self.viewers.write(to: second, atomically: true, encoding: .utf8)
            let twice = #expect(throws: CLIError.self) { try PolicyFolder.read(folder) }
            #expect(twice?.description.contains("team/b.yml: The policy 'billing-viewers' is also in a.yaml") == true)

            try Self.viewers.replacingOccurrences(of: "billing-viewers", with: "others")
                .write(to: second, atomically: true, encoding: .utf8)
            #expect(try PolicyFolder.read(folder).map(\.name) == ["billing-viewers", "others"])
            #expect(try PolicyFolder.setName(of: folder) == "access")
        }
    }

    @Test("An export doesn't replace a file that says something else")
    func exporting() throws {
        try withTemporaryDirectory { directory in
            let folder = directory.appendingPathComponent("access")
            var policy = try PolicyFile.parse(Self.viewers)
            #expect(try PolicyFolder.write([policy], to: folder, replacing: false).count == 1)
            #expect(try PolicyFolder.write([policy], to: folder, replacing: false).isEmpty)
            #expect(try PolicyFolder.read(folder) == [policy])

            policy.permissions = ["editor"]
            #expect(throws: CLIError.self) { try PolicyFolder.write([policy], to: folder, replacing: false) }
            #expect(try PolicyFolder.read(folder)[0].permissions == ["viewer", "vm:restart"])
            #expect(try PolicyFolder.write([policy], to: folder, replacing: true).count == 1)
            #expect(try PolicyFolder.read(folder) == [policy])
        }
    }

    @Test("A plan says what changes and who gains or loses what")
    func planText() {
        let plan = PolicyPlanText.Plan(
            set: "access", fingerprint: "f",
            changes: [
                .init(
                    name: "viewers", kind: .change,
                    fields: [.init(field: "allow", before: ["viewer"], after: ["viewer", "vm:restart"])]),
                .init(name: "old", kind: .remove, fields: [.init(field: "allow", before: ["admin"], after: [])]),
                .init(name: "same", kind: .takeOver, fields: []),
            ], unchanged: 4,
            access: [
                .init(
                    effect: .allow, who: "group/Payments", _where: "project/billing", added: ["vm:restart"],
                    removed: [], conditional: false),
                .init(
                    effect: .block, _where: "folder/Production", added: [], removed: ["vm:delete"], conditional: true),
            ], moreAccess: 0)
        #expect(
            PolicyPlanText.lines(plan) == """
                Set 'access': 0 to add, 1 to change, 1 to remove, 1 to take over, 4 unchanged

                ~ viewers
                    + allow: vm:restart

                - old
                    allow: admin

                = same
                    It exists and says the same. From now on it is managed from these files.

                Who gains or loses access, as far as these files say:
                  group/Payments on project/billing gains vm:restart
                  everyone on folder/Production is no longer blocked from vm:delete, under a condition
                """)
    }

    @Test("A plan that only changes how long a policy lasts says so")
    func planOfAnEnd() {
        func last(_ field: String) -> String? {
            PolicyPlanText.lines(
                .init(
                    set: "access", fingerprint: "f",
                    changes: [
                        .init(name: "oncall", kind: .change, fields: [.init(field: field, before: ["a"], after: ["b"])])
                    ],
                    unchanged: 0, access: [], moreAccess: 0)
            ).split(separator: "\n").last.map(String.init)
        }
        #expect(last("until") == "Nobody gains or loses a permission now, but some last for another time.")
        #expect(last("description") == "Nobody gains or loses a permission.")
    }
}

extension Components.Schemas.AccessPolicyFileWhere: @retroactive ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .case1(value) }
}

import Foundation
import StratoAPIClient
import Testing

@testable import StratoCLICore

@Suite("Policies")
struct PolicyTests {
    private static let billing = "00000000-0000-0000-0000-0000000000a1"
    private static let web = "00000000-0000-0000-0000-0000000000b1"
    private static let bob = "00000000-0000-0000-0000-0000000000c1"

    private static func policy(_ changes: [String: Any?] = [:]) throws -> Components.Schemas.AccessPolicy {
        var fields: [String: Any] = [
            "id": UUID().uuidString, "organizationId": UUID().uuidString, "name": "billing-viewers",
            "effect": "allow", "permissions": ["viewer", "vm:restart"], "everyone": false,
            "who": [["type": "virtual_machine", "id": web, "name": "web-1", "project": "billing"]], "except": [],
            "where": [["type": "project", "id": billing, "name": "billing"]], "hiddenPlaces": 0, "ended": false,
            "origin": "manual", "canChange": true, "canDetach": false, "revision": 1,
        ]
        for (key, value) in changes { fields[key] = value }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            Components.Schemas.AccessPolicy.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    private func withClient(
        _ transport: MockTransport, clearing fields: [String] = [], organization: String? = "org-1",
        _ test: (PolicyClient) async throws -> Void
    ) async throws {
        try await withTemporaryDirectoryAsync { directory in
            let store = CredentialStore(directory: directory)
            try store.store(StoredCredentials(accessToken: "st", refreshToken: "rt"), for: "test")
            let session = StratoClient.authenticatedSession(
                serverURL: URL(string: "https://strato.example.com")!, contextName: "test", credentialStore: store,
                explicitNulls: fields, transport: transport)
            try await test(PolicyClient(client: session.client, organization: organization))
        }
    }

    // MARK: - Ends

    @Test("An end is a length of time, a day that still counts, or a time")
    func ends() throws {
        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        let now = try Date("2026-12-29T12:00:00Z", strategy: .iso8601)
        for (text, end) in [
            ("12h", "2026-12-30T00:00:00Z"), ("30d", "2027-01-28T12:00:00Z"), ("2w", "2027-01-12T12:00:00Z"),
            // The whole day counts where the command runs.
            ("2027-01-31", "2027-02-01T05:00:00Z"), ("2027-01-31T18:00:00Z", "2027-01-31T18:00:00Z"),
            ("2027-01-31T18:00:00+02:00", "2027-01-31T16:00:00Z"),
        ] {
            #expect(
                try PolicyEnd.parse(text, now: now, timeZone: newYork) == Date(end, strategy: .iso8601), "\(text)")
        }
    }

    @Test(
        "Text that is no end is refused",
        arguments: ["", "d", "0d", "-3d", "soon", "2027-02-30", "2027-1-31", "3m"]
            + ["2027-02-30T18:00:00Z", "2027-01-31T18:00:00Zjunk", "2027-01-31T25:00:00Z", "2027-01-31T18:00"])
    func invalidEnds(text: String) {
        #expect(throws: CLIError.self) { try PolicyEnd.parse(text) }
    }

    // MARK: - Names

    @Test("Names go to the server together, and come back in their places")
    func lookup() async throws {
        let transport = MockTransport(responses: [
            .init(
                statusCode: 200,
                json: """
                    {"who":[{"type":"virtual_machine","id":"\(Self.web)","name":"web-1","project":"billing"},
                    {"type":"user","id":"\(Self.bob)","name":"bob"}],
                    "where":[{"type":"project","id":"\(Self.billing)","name":"billing"}]}
                    """)
        ])
        try await withClient(transport) { policies in
            let names = try await policies.names(
                who: ["vm/web-1"], except: ["user/bob"], places: ["project/billing"])
            #expect(names.who.map(\.id) == [Self.web])
            #expect(names.except.map(\.id) == [Self.bob])
            #expect(names.places.map(\._type) == [.project])
        }
        let request = try #require(transport.recordedRequests.first)
        #expect(request.path == "/api/policies/lookup")
        let sent = try JSONSerialization.jsonObject(with: Data(request.bodyText.utf8)) as? NSDictionary
        #expect(
            sent == [
                "organizationId": "org-1", "who": ["vm/web-1", "user/bob"], "where": ["project/billing"],
            ] as NSDictionary)
    }

    @Test("A label is text with an escaped key, and goes to the server by key and value")
    func labels() async throws {
        for (text, key, value) in [
            ("team=payments", "team", "payments"), ("team", "team", nil), ("team=", "team", ""),
            (#"a\=b\\=c=d"#, #"a=b\"#, "c=d"),
        ] {
            let label = try PolicyLabel.parse(text)
            #expect(label == .init(key: key, value: value))
            #expect(PolicyLabel.text(label) == text)
        }
        #expect(throws: CLIError.self) { try PolicyLabel.parse("=x") }

        let transport = MockTransport(responses: [
            .init(
                statusCode: 200,
                json: """
                    {"who":[{"type":"label","id":"\(Self.web)","name":"team=payments","key":"team",
                    "value":"payments"}],"where":[]}
                    """)
        ])
        try await withClient(transport) { policies in
            let names = try await policies.names(who: ["label/team=payments"], except: [], places: [])
            #expect(names.who == [.init(_type: .label, key: "team", value: "payments")])
        }
    }

    @Test("Only machines can be added to a group's machines")
    func machines() async throws {
        let web = #"{"type":"virtual_machine","id":"\#(Self.web)","name":"web-1","project":"billing"}"#
        let bob = #"{"type":"user","id":"\#(Self.bob)","name":"bob"}"#
        let transport = MockTransport(responses: [
            .init(statusCode: 200, json: #"{"who":[\#(web)],"where":[]}"#),
            .init(statusCode: 200, json: #"{"who":[\#(web),\#(bob)],"where":[]}"#),
        ])
        try await withClient(transport) { policies in
            let machines = try await policies.machines(["vm/web-1"])
            #expect(machines.map(\.type) == [.virtualMachine])
            #expect(machines.map(\.id) == [Self.web])
            await #expect(throws: CLIError.self) { try await policies.machines(["vm/web-1", "user/bob"]) }
        }
    }

    @Test("Without names nothing is asked, and an unknown policy is an error")
    func nothingFound() async throws {
        let transport = MockTransport(responses: [
            .init(statusCode: 200, json: #"{"items":[],"total":0,"limit":50,"offset":0}"#)
        ])
        try await withClient(transport) { policies in
            _ = try await policies.names(who: [], except: [], places: [])
            #expect(transport.recordedRequests.isEmpty)
            await #expect(throws: CLIError.self) { try await policies.policy("missing") }
        }
        let query = try #require(transport.recordedRequests.first?.query)
        #expect(query.contains("name=missing") && query.contains("organization=org-1"))
    }

    @Test("Removing an end sends null, and leaves out what stays")
    func clearing() async throws {
        let transport = MockTransport(responses: [.init(statusCode: 409, json: #"{"error":true,"reason":"changed"}"#)])
        try await withClient(transport, clearing: ["until"]) { policies in
            // The answer to it doesn't matter here.
            await #expect(throws: (any Error).self) {
                try await policies.client.updateAccessPolicy(
                    path: .init(policyID: Self.billing), body: .json(.init(revision: 4)))
            }
        }
        let request = try #require(transport.recordedRequests.first)
        let sent = try JSONSerialization.jsonObject(with: Data(request.bodyText.utf8)) as? NSDictionary
        #expect(sent == ["revision": 4, "until": NSNull()] as NSDictionary)
    }

    // MARK: - Output

    @Test("A policy's table uses names that the commands take back")
    func table() throws {
        let end = "2027-02-01T05:00:00Z"
        let text = PolicySummary.table(
            [
                try Self.policy(["hiddenPlaces": 2]),
                try Self.policy([
                    "name": "no-deletes", "effect": "block", "everyone": true, "who": [], "until": end, "ended": true,
                ]),
                try Self.policy([
                    "who": [
                        ["type": "label", "id": Self.bob, "name": "team=payments", "key": "team", "value": "payments"]
                    ],
                    "where": [
                        [
                            "type": "project", "id": Self.billing, "name": "shop",
                            "labels": [["key": "class", "value": "restricted"]], "sameLabels": ["team"],
                        ]
                    ],
                ]),
                try Self.policy(["customRoleId": Self.web, "customRoleName": "Restarter", "permissions": []]),
            ], date: { _ in "DATE" }
        ).render()
        #expect(text.contains("vm/billing/web-1"))
        #expect(text.contains("project/billing, 2 you can't see"))
        #expect(text.contains("everyone") && text.contains("ended DATE"))
        #expect(text.contains("label/team=payments"))
        #expect(text.contains("project/shop with class=restricted and same team"))
        #expect(text.contains("custom role Restarter"))
    }

    @Test("A long list is cut in the table and whole in the detail")
    func longLists() throws {
        let policy = try Self.policy(["permissions": ["vm:read", "vm:start", "vm:stop", "vm:restart"]])
        #expect(PolicySummary.table([policy], date: { _ in "" }).render().contains("vm:read, vm:start and 2 more"))
        #expect(PolicySummary.detail(policy, date: { _ in "" }).render().contains("vm:stop, vm:restart"))
    }

    @Test("A policy is unused once it had the time to be used")
    func unused() throws {
        func days(_ ago: Int) -> String { Date(timeIntervalSinceNow: -86400 * Double(ago)).formatted(.iso8601) }
        func policy(since: Int, last: Int? = nil) throws -> PolicySummary.Policy {
            var over: [String: Any] = ["usageSince": days(since)]
            if let last { over["lastUsed"] = String(days(last).prefix(10)) }
            return try Self.policy(over)
        }
        let policies = [
            try policy(since: 89), try policy(since: 91), try policy(since: 200, last: 91),
            try policy(since: 200, last: 5),
        ]
        #expect(policies.map { PolicySummary.isUnused($0, days: 90) } == [false, true, true, false])
        #expect(PolicySummary.isUnused(policies[3], days: 3))
        let text = PolicySummary.table(policies, date: { _ in "DATE" }).render()
        #expect(text.contains("not enough history yet") && text.contains("not since DATE"))
        #expect(text.contains(String(days(5).prefix(10))))

        let usage = PolicySummary.Usage(
            enoughHistory: true, actions: [], unused: ["vm:stop"], withoutUnused: ["vm:read", "vm:start"])
        let detail = PolicySummary.detail(policies[3], usage: usage, date: { _ in "DATE" }).render()
        #expect(detail.contains("vm:stop") && detail.contains("vm:read, vm:start"))
        #expect(["90d", "90", "0d", "d", "-1d"].map(PolicySummary.days) == [90, nil, nil, nil, nil])
    }

    @Test("Saving a policy without an end says so")
    func saved() throws {
        let policy = try Self.policy()
        #expect(
            PolicySummary.saved(policy, "created", date: { _ in "DATE" })
                == "Policy 'billing-viewers' created. It has no end.")
        #expect(
            PolicySummary.saved(
                try Self.policy(["until": "2027-02-01T05:00:00Z"]), "changed", date: { _ in "DATE" })
                == "Policy 'billing-viewers' changed. It ends DATE.")
    }

    @Test("A dry run says who loses what, and that nothing was saved")
    func preview() {
        let text = PolicySummary.preview(
            .init(
                actions: ["vm:delete"], people: 1, machines: 2,
                affected: [
                    .init(id: "p", name: "billing-admins", kind: .policy, actions: ["vm:delete"], conditional: true)
                ],
                hiddenAffected: 1), blocks: true)
        #expect(
            text == """
                Would block 1 permission: vm:delete
                For 1 person and 2 machines
                It would take permissions from:
                  billing-admins (in some cases): vm:delete
                  1 that you can't see
                Nothing was saved.
                """)
    }
}

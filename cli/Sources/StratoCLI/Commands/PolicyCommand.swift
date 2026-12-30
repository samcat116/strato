import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

/// Policies: what is allowed or blocked, for whom, where and until when (#2006).
struct PolicyCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "policy", abstract: "Allow or block what people and machines do.",
        discussion: """
            Name who and where by type and name or ID, such as user/bob@example.com, group/payments,
            project/billing or vm/billing/web-1. Put the project in front when a name fits more than one.
            label/team=payments means everyone in the groups that carry the label.

            Custom policies written in Cedar moved to 'strato custom-policy'.
            """,
        subcommands: [
            List.self, Get.self, Create.self, Update.self, Delete.self, Plan.self, Apply.self, Export.self,
            Detach.self,
        ])

    struct Scope: ParsableArguments {
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: "Organization id (defaults to the context's organization).") var org: String?

        func client(clearing fields: [String] = []) throws -> PolicyClient {
            let env = try CLIEnvironment.resolve(global)
            return PolicyClient(
                client: env.makeClient(explicitNulls: fields), organization: org ?? env.context.organization)
        }
    }

    static func date(_ date: Date) -> String { formatDate(date) }

    /// Reads `90d`.
    static func days(_ text: String) throws -> Int {
        guard let days = PolicySummary.days(text) else {
            throw ValidationError("Give a number of days, such as 90d.")
        }
        return days
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list", abstract: "List policies of the organization, of a place or of someone.")
        @OptionGroup var scope: Scope
        @OptionGroup var paging: ListOptions
        @Option(name: .customLong("where"), help: "Policies set at this place, such as project/billing.")
        var place: String?
        @Flag(name: .long, help: "With --where, also those set above it.") var inherited = false
        @Option(name: .long, help: "Policies that reach someone, such as user/bob@example.com or vm/web-1.")
        var who: String?
        @Option(
            name: .long, help: "Only policies that nobody used for this many days, such as 90d.",
            transform: PolicyCommand.days)
        var unused: Int?

        func validate() throws {
            guard place == nil || who == nil else { throw ValidationError("Use either --where or --who.") }
            guard !inherited || place != nil else { throw ValidationError("--inherited needs --where.") }
        }

        func run() async throws {
            try await runHandlingCLIErrors {
                try requireListSlice(limit: paging.limit, offset: paging.offset)
                let policies = try scope.client()
                let names = try await policies.names(
                    who: who.map { [$0] } ?? [], except: [], places: place.map { [$0] } ?? [])
                let node = names.places.first.map { "\($0._type.rawValue)/\($0.id)" }
                let principal = try names.who.first.map {
                    guard let id = $0.id else {
                        throw CLIError.config("--who takes one person, group or machine here, not a label.")
                    }
                    return "\($0._type.rawValue)/\(id)"
                }
                let organization = node == nil && principal == nil ? try await policies.organizationID() : nil
                // How long something is unused is decided here, so --limit counts what is left.
                let (first, count) = unused == nil ? (paging.offset, paging.limit) : (0, nil)
                let all = try await collectListItems(limit: count, offset: first, id: { $0.id }) { limit, offset in
                    let page = try await policies.client.listAccessPolicies(
                        query: .init(
                            organization: organization, _where: node, inherited: node == nil ? nil : inherited,
                            who: principal, limit: limit, offset: offset)
                    ).ok.body.json
                    return (page.items, page.total, page.offset)
                }
                let found =
                    unused.map { days in
                        let unused = all.filter { PolicySummary.isUnused($0, days: days) }.dropFirst(paging.offset)
                        return Array(unused.prefix(paging.limit ?? unused.count))
                    } ?? all
                try printResult(found, format: scope.global.output) {
                    PolicySummary.table(found, date: PolicyCommand.date)
                }
            }
        }
    }

    struct Get: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Show a policy.")
        @OptionGroup var scope: Scope
        @Argument(help: "Policy name or id.") var policy: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let policies = try scope.client()
                let found = try await policies.policy(policy)
                // Only the table shows it. A server from before this doesn't know it.
                let usage =
                    scope.global.output == .table
                    ? try? await policies.client.getAccessPolicyUsage(path: .init(policyID: found.id)).ok.body.json
                    : nil
                try printResult(found, format: scope.global.output) {
                    PolicySummary.detail(found, usage: usage, date: PolicyCommand.date)
                }
            }
        }
    }

    /// What a policy says. All of it is optional for a change.
    struct Content: ParsableArguments {
        @Option(name: .long, help: "A permission to allow, such as vm:restart, viewer or vm:editor. Repeat for more.")
        var allow: [String] = []
        @Option(name: .long, help: "A permission to block, such as vm:delete, vm:* or *. Repeat for more.")
        var block: [String] = []
        @Option(
            name: .long,
            help: """
                Who it is for: user/EMAIL, group/NAME, label/KEY=VALUE, vm/NAME, sandbox/NAME, \
                service-account/NAME. \
                A block can be for everyone. Repeat for more.
                """)
        var who: [String] = []
        @Option(name: .long, help: "Who a block skips. Repeat for more.") var except: [String] = []
        @Option(
            name: .customLong("where"),
            help:
                "Where it applies, with everything inside: org/NAME, folder/NAME, project/NAME, vm/NAME. Repeat for more."
        )
        var places: [String] = []
        @Option(
            name: .long,
            help: "Only what has this label there, such as class=restricted, or class for any value. Repeat for more.")
        var label: [String] = []
        @Option(name: .long, help: "Only what has the same value of this label as who asks. Repeat for more.")
        var sameLabel: [String] = []
        @Option(name: .long, help: "What a block with --label does with what lacks the label: block or allow.")
        var unlabeled: Unlabeled?
        @Option(name: .long, help: "When it ends: 12h, 30d, 2w, a day such as 2027-01-31, or an ISO 8601 time.")
        var until: String?
        @Option(name: .long, help: "A Cedar expression that must also hold.") var when: String?
        @Option(name: .long, help: "Description.") var description: String?
        @Flag(name: .long, help: "Show what it would do, and save nothing.") var dryRun = false

        enum Unlabeled: String, ExpressibleByArgument { case block, allow }

        var everyone: Bool { who.contains("everyone") }
        var isNarrowed: Bool { !label.isEmpty || !sameLabel.isEmpty }

        func validate() throws {
            guard allow.isEmpty || block.isEmpty else {
                throw ValidationError("One policy allows or blocks. Use either --allow or --block.")
            }
            guard !everyone || who.count == 1 else {
                throw ValidationError("'everyone' already includes the others in --who.")
            }
            guard !isNarrowed || !places.isEmpty else {
                throw ValidationError("--label and --same-label narrow the places in --where, so give those too.")
            }
            if let until { _ = try PolicyEnd.parse(until) }
        }

        func names(_ policies: PolicyClient) async throws -> PolicyClient.Names {
            let labels = try label.map(PolicyLabel.parse)
            var names = try await policies.names(who: everyone ? [] : who, except: except, places: places)
            for index in names.places.indices {
                if !labels.isEmpty { names.places[index].labels = labels }
                if !sameLabel.isEmpty { names.places[index].sameLabels = sameLabel }
            }
            return names
        }
    }

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "create", abstract: "Add a policy.",
            discussion: """
                strato policy create billing-viewers --allow viewer --allow vm:restart \\
                  --who vm/web-1 --who sandbox/ci-runner --who group/payments --where project/billing
                strato policy create bob-on-web-1 --allow vm:editor \\
                  --who user/bob@example.com --where vm/web-1 --until 30d
                strato policy create no-deletes --block vm:delete --who everyone \\
                  --except group/platform --where folder/production
                strato policy create payments-machines --allow vm:operator \\
                  --who label/team=payments --where folder/production --label team=payments
                """)
        @OptionGroup var scope: Scope
        @OptionGroup var content: Content
        @Argument(help: "A name of lowercase letters, digits and hyphens.") var name: String

        func validate() throws {
            guard !content.allow.isEmpty || !content.block.isEmpty else {
                throw ValidationError("Say what it does with --allow or --block.")
            }
            guard !content.who.isEmpty else { throw ValidationError("Say who it is for with --who.") }
            guard !content.places.isEmpty else { throw ValidationError("Say where it applies with --where.") }
            let needsUnlabeled = content.isNarrowed && !content.block.isEmpty
            guard needsUnlabeled == (content.unlabeled != nil) else {
                throw ValidationError(
                    needsUnlabeled
                        ? "Say with --unlabeled block or allow what happens to what lacks the label."
                        : "--unlabeled is only for a block with --label or --same-label.")
            }
        }

        func run() async throws {
            try await runHandlingCLIErrors {
                let policies = try scope.client()
                let names = try await content.names(policies)
                let request = Components.Schemas.AccessPolicyCreateRequest(
                    name: name, description: content.description, effect: content.block.isEmpty ? .allow : .block,
                    permissions: content.allow + content.block, everyone: content.everyone, who: names.who,
                    except: names.except, _where: names.places,
                    unlabeled: content.unlabeled.flatMap { .init(rawValue: $0.rawValue) },
                    until: try content.until.map { try PolicyEnd.parse($0) },
                    when: content.when)
                if content.dryRun {
                    try await PolicyCommand.preview(
                        request, replaces: nil, policies: policies, format: scope.global.output)
                    return
                }
                let saved = try await policies.client.createAccessPolicy(body: .json(request)).created.body.json
                try PolicyCommand.report(saved, "created", format: scope.global.output)
            }
        }
    }

    struct Update: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "update", abstract: "Change a policy.",
            discussion: "What you leave out stays. A list you give replaces the whole list, so repeat what should stay."
        )
        @OptionGroup var scope: Scope
        @OptionGroup var content: Content
        @Argument(help: "Policy name or id.") var policy: String
        @Option(name: .long, help: "New name.") var name: String?
        @Flag(name: .long, help: "Remove the end.") var noUntil = false
        @Flag(name: .long, help: "Remove the condition.") var noWhen = false
        @Flag(name: .long, help: "Remove everyone from --except.") var noExcept = false

        func validate() throws {
            guard !noUntil || content.until == nil, !noWhen || content.when == nil,
                !noExcept || content.except.isEmpty
            else { throw ValidationError("An option and the one that removes it can't go together.") }
        }

        func run() async throws {
            try await runHandlingCLIErrors {
                let cleared = (noUntil ? ["until"] : []) + (noWhen ? ["when"] : [])
                let policies = try scope.client(clearing: cleared)
                let current = try await policies.policy(policy)
                let permissions = content.allow + content.block
                guard permissions.isEmpty || content.block.isEmpty == (current.effect == .allow) else {
                    throw CLIError.config(
                        "'\(current.name)' \(current.effect.rawValue)s, and that can't change. Add a new policy.")
                }
                let names = try await content.names(policies)
                let until = try content.until.map { try PolicyEnd.parse($0) }
                if content.dryRun {
                    try await PolicyCommand.preview(
                        try merged(current, names: names, until: until), replaces: current.id, policies: policies,
                        format: scope.global.output)
                    return
                }
                let saved = try await policies.client.updateAccessPolicy(
                    path: .init(policyID: current.id),
                    body: .json(
                        .init(
                            revision: current.revision, name: name, description: content.description,
                            permissions: permissions.isEmpty ? nil : permissions,
                            everyone: content.everyone ? true : nil,
                            who: content.who.isEmpty || content.everyone ? nil : names.who,
                            except: content.except.isEmpty && !noExcept ? nil : names.except,
                            _where: content.places.isEmpty ? nil : names.places,
                            unlabeled: content.unlabeled.flatMap { .init(rawValue: $0.rawValue) }, until: until,
                            when: content.when))
                ).ok.body.json
                try PolicyCommand.report(saved, "changed", format: scope.global.output)
            }
        }

        /// The whole policy after the change, which is what a preview takes.
        private func merged(
            _ current: Components.Schemas.AccessPolicy, names: PolicyClient.Names, until: Date?
        ) throws -> Components.Schemas.AccessPolicyCreateRequest {
            let permissions = content.allow + content.block
            guard current.hiddenPlaces == 0 || !content.places.isEmpty else {
                throw CLIError.config("This policy also applies to places you can't see, so there is no preview of it.")
            }
            guard current.customRoleId == nil || !permissions.isEmpty else {
                throw CLIError.config("This policy uses a custom role. Pass --allow to preview it with permissions.")
            }
            let keepsWho = content.who.isEmpty
            func same(_ named: [Components.Schemas.AccessPolicyNamedPrincipal]) -> [Components.Schemas.AccessPolicyWho]
            {
                named.map { .init(_type: $0._type, id: $0.key == nil ? $0.id : nil, key: $0.key, value: $0.value) }
            }
            let places: [Components.Schemas.AccessPolicyPlace] =
                content.places.isEmpty
                ? current._where.map {
                    .init(_type: $0._type, id: $0.id, labels: $0.labels, sameLabels: $0.sameLabels)
                } : names.places
            let isNarrowed = places.contains { $0.labels != nil || $0.sameLabels != nil }
            let unlabeled = content.unlabeled?.rawValue ?? (isNarrowed ? current.unlabeled?.rawValue : nil)
            return .init(
                name: name ?? current.name, description: content.description ?? current.description,
                effect: current.effect, permissions: permissions.isEmpty ? current.permissions : permissions,
                everyone: keepsWho ? current.everyone : content.everyone,
                who: keepsWho ? same(current.who) : names.who,
                except: content.except.isEmpty && !noExcept
                    ? same(current.except) : names.except,
                _where: places, unlabeled: unlabeled.flatMap { .init(rawValue: $0) },
                until: noUntil ? nil : until ?? current.until, when: noWhen ? nil : content.when ?? current.when)
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a policy.")
        @OptionGroup var scope: Scope
        @Argument(help: "Policy name or id.") var policy: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let policies = try scope.client()
                let found = try await policies.policy(policy)
                _ = try await policies.client.deleteAccessPolicy(
                    path: .init(policyID: found.id), query: .init(revision: found.revision)
                ).noContent
                try printAcknowledgment(
                    "Policy '\(found.name)' deleted.", ids: ["policyId": found.id], format: scope.global.output)
            }
        }
    }

    fileprivate static func report(
        _ policy: Components.Schemas.AccessPolicy, _ verb: String, format: OutputFormat
    ) throws {
        switch format {
        case .table: print(PolicySummary.saved(policy, verb, date: date))
        case .json: print(try renderJSON(policy))
        }
    }

    fileprivate static func preview(
        _ request: Components.Schemas.AccessPolicyCreateRequest, replaces: String?, policies: PolicyClient,
        format: OutputFormat
    ) async throws {
        let preview = try await policies.client.previewAccessPolicy(
            body: .json(
                .init(
                    replaces: replaces, name: request.name, description: request.description, effect: request.effect,
                    permissions: request.permissions, everyone: request.everyone, who: request.who,
                    except: request.except, _where: request._where,
                    unlabeled: request.unlabeled.flatMap { .init(rawValue: $0.rawValue) }, until: request.until,
                    when: request.when))
        ).ok.body.json
        switch format {
        case .table: print(PolicySummary.preview(preview, blocks: request.effect == .block))
        case .json: print(try renderJSON(preview))
        }
    }
}

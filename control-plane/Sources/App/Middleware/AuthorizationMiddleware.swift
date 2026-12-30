import Fluent
import Vapor

// IAM phase 5 (issue #482): the structurally default-deny authorization
// middleware, replacing SpiceDBAuthMiddleware's arrangement where only
// /api/vms and /api/sandboxes were middleware-guarded and every other route
// relied on its handler remembering to check.
//
// Every route the application registers must fall into exactly one class:
//
//  - **public**: reachable without a session. The explicit allowlist — login,
//    health, the agent mTLS surfaces, the SCIM data plane. Everything the
//    phase-5 pre-cutover audit (docs/architecture/iam.md) identified as
//    deliberately session-free.
//  - **personOnly**: about the signed-in person (my API keys, my passkeys, my
//    OAuth sessions). Authorization is row scoping to their own user record,
//    which a service account or workload doesn't have, so those get a 403.
//  - **loginOnly**: open to any authenticated caller, but outside the IAM
//    resource tree: row scoping by construction (the operation-initiator
//    fallback, my fleet runs) or endpoints which gate per resource internally
//    (can-i/who-can).
//  - **handlerChecked**: authenticated here, authorized in the handler
//    through the evaluator. The handler alone knows the exact permission and
//    resource, so it holds the only check (#1999). The middleware asserts after
//    the fact that the handler actually evaluated a decision, so a forgotten
//    check fails the test suite instead of silently serving.
//
// A route that matches no class is denied outright, and `assertAllRoutesClassified`
// fails boot if a route is registered without one — adding an endpoint forces
// a classification decision.
//
// There is no system-admin short-circuit here anymore: admins are allowed by
// the `platform-system-admin` tier-1 policy inside the evaluator, so their
// activity lands in the decision log and policies that block bind them too.
struct AuthorizationMiddleware: AsyncMiddleware {

    enum RouteClass: Equatable {
        case isPublic
        case personOnly
        case loginOnly
        case handlerChecked
    }

    /// The caller's own identity plane. "You" has no meaning there for a
    /// machine. These, and the handlers that call `requireActingUser`, are the
    /// only routes that need a person; on any other, roles decide.
    private static let personOnlyPrefixes = [
        "/api/api-keys",  // self-scoped by construction; others' keys are 404
        // The caller's own passkeys. Self-scoped by construction — the path
        // says `me`, so there is no other user's record to reach — and matched
        // before the `/api/users` handler-checked prefix below.
        "/api/users/me",
        "/api/oauth",  // the caller's own device approvals and CLI sessions
    ]

    /// Login required, authorization is row scoping in the handler,
    /// deliberately outside the IAM tree (see the pre-cutover audit in
    /// docs/architecture/iam.md for why each is here). A machine is scoped to
    /// what it started, as a person is.
    private static let loginOnlyPrefixes = [
        "/api/vm-fleet-runs",  // initiator and exact credential scoped; per-VM checks at confirmation
        "/api/operations",  // initiator-may-read fallback; non-initiators 404
        "/api/authorization",  // can-i / who-can gate per queried resource internally
        "/api/sandbox-previews",  // how this deployment serves previews; names no resource
    ]

    /// Route prefixes whose handlers authorize through the evaluator
    /// (`req.can` / `req.authorize` with a canonical action and IAM node, or
    /// `req.requirePlatformAction()` for the deployment's own surfaces).
    private static let handlerCheckedPrefixes = [
        // Identity plane. A user record is a Cedar resource (`IAMNodeType.user`),
        // so reading, updating and deleting one is an ordinary evaluator check:
        // `platform-user-self` for your own record, `platform-system-admin` for
        // anyone else's. `POST /api/users` (invite) has no record yet to name, so
        // it is decided on the platform node. `/api/users/register` is public and is
        // matched earlier.
        "/api/users",
        "/api/organizations",
        "/api/projects",
        "/api/vms",
        "/api/sandboxes",
        "/api/vm-cpu-types",
        "/api/volumes",
        "/api/volume-snapshots",
        "/api/buckets",
        "/api/networks",
        "/api/load-balancers",
        "/api/images",
        "/api/floating-ips",
        "/api/floating-ip-pools",
        "/api/security-groups",
        "/api/dns-zones",
        "/api/agents",
        "/api/storage-devices",
        "/api/agent-enrollments",
        "/api/sites",
        "/api/quotas",
        "/api/iam",
        "/api/policies",
        "/api/hierarchy",
        "/api/audit-events",
        "/api/release",
        "/api/label-changes",
        "/api/workload-identity",
        // Workload principals (issue #491): service-account CRUD authorizes
        // per-node via the evaluator; the registry surface is system-admin.
        "/api/service-accounts",
        "/api/workload-registrations",
        // SCIM token management (the data plane under /scim/v2 is public,
        // matched earlier).
        "/organizations",
    ]

    /// Classify a path (a concrete request path, or a registered route
    /// pattern — the predicates only inspect constant segments, so both
    /// work). Returns nil for a path no class claims: denied at runtime,
    /// rejected at boot.
    static func classify(path: String) -> RouteClass? {
        // Public allowlist. Split into small sub-expressions: a single long
        // `||` chain trips the Swift type-checker.
        // `/agent/desired-state` is the desired-state long-poll (STR-146):
        // agents fetch their sync with their SPIFFE SVID over mTLS, and the
        // handler authenticates the forwarded client certificate itself.
        // Matched *exactly*, not as a prefix — `publicPrefixes` below is
        // `hasPrefix`, so listing it there would silently make a future
        // `/agent/desired-state-history` public too.
        let exactPublic: Set<String> = [
            "/api/docs", "/api/openapi.yaml", "/agent/desired-state", "/agent/update/v1",
            // Authenticates its own deployment token in the handler.
            DNSZoneExportController.path,
            // The wrapper has no secret; the bootstrap exchange authenticates
            // its own short-lived `enroll_v1_` bearer in the handler.
            "/api/agent-enrollments/install", "/api/agent-enrollments/bootstrap",
        ]
        // `/ssf/events` is the RFC 8935 push-delivery endpoint: transmitters
        // authenticate with a per-stream bearer token checked in-handler.
        // `/api/public/` serves the login page (SSO provider discovery), so it
        // must be reachable without a session.
        // `/oauth/` is the RFC 8628 device-grant surface: the polling CLI has
        // no credentials yet. The approval/management endpoints live under
        // `/api/oauth/` and stay session-gated.
        let publicPrefixes = [
            "/health", "/auth", "/api/users/register", "/agent/ws", "/ssf/events/", "/api/public/",
            "/oauth/",
        ]
        // Image-download URLs: agents fetch base images with their SPIFFE SVID
        // over mTLS, not a session; the handler authenticates the forwarded
        // client certificate (or a user session) itself.
        let isAgentDownload = path.hasPrefix("/api/projects/") && path.hasSuffix("/download")
        // Guest JWT-SVID and certificate minting authenticates the hosting agent's forwarded
        // client certificate in-handler, then performs its own placement and
        // audience-policy checks. A user session is neither accepted nor a
        // substitute for that SVID-mTLS identity.
        let isAgentIdleAdmission = path.hasPrefix("/agent/sandboxes/") && path.hasSuffix("/idle-admission")
        let isAgentGuestIdentityMint =
            path.hasPrefix("/agent/vms/") && path.hasSuffix("/jwt-svid")
            || AgentGuestCertificateController.serves(path: path)
        // Snapshot artifact transfer (issue #428): agents stream exported
        // snapshot artifacts up and down with their SPIFFE SVID over mTLS;
        // the handler authenticates the forwarded client certificate before
        // touching any bytes.
        let isAgentSnapshotArtifact =
            path.hasPrefix("/api/sandboxes/") && path.contains("/snapshots/")
            && path.contains("/artifacts/")
        // The files of exported volume snapshots (STR-12) likewise.
        // Routes whose path has a dynamic segment before the public part, so a
        // flat prefix can't express them: exempt when the path starts with
        // `prefix` AND contains `infix`. The SCIM data plane
        // (/organizations/:id/scim/v2/**) is like /ssf/events/: IdPs
        // authenticate with an org-scoped `scim_` bearer token checked
        // in-handler and never carry a user session. (Token *management* lives
        // under /organizations/:id/settings/scim-tokens and stays guarded.)
        let publicPrefixInfixPairs: [(prefix: String, infix: String)] = [
            ("/organizations/", "/scim/v2")
        ]
        let isPublicPrefixInfix = publicPrefixInfixPairs.contains { pair in
            path.hasPrefix(pair.prefix) && path.contains(pair.infix)
        }
        if exactPublic.contains(path) || publicPrefixes.contains(where: { path.hasPrefix($0) })
            || isAgentDownload || isAgentGuestIdentityMint || isAgentSnapshotArtifact || isAgentIdleAdmission
            || isPublicPrefixInfix || AgentVolumeSnapshotExportController.serves(path: path)
        {
            return .isPublic
        }

        if personOnlyPrefixes.contains(where: { path.hasPrefix($0) }) {
            return .personOnly
        }
        if loginOnlyPrefixes.contains(where: { path.hasPrefix($0) }) {
            return .loginOnly
        }
        if handlerCheckedPrefixes.contains(where: { path.hasPrefix($0) }) {
            return .handlerChecked
        }
        return nil
    }

    /// A request's class, with the test-only override applied.
    ///
    /// Individual tests register ad-hoc routes (a bare `/resource` behind the
    /// credential-restriction middleware, say) that no production class covers.
    /// They declare those prefixes via `testOnlyLoginRoutePrefixes`; honored
    /// only under `.testing`, so production classification stays closed.
    ///
    /// Shared with `CredentialRestrictionMiddleware`, which decides whether an
    /// evaluator decision is coming from the same classification this one
    /// enforces. Two spellings of "is this route evaluator-gated" would be two
    /// chances to disagree, and the disagreement that matters is the one where
    /// both decide the other is handling it.
    static func classify(request: Request) -> RouteClass? {
        let path = request.url.path
        if let classified = classify(path: path) { return classified }
        if request.application.environment == .testing,
            request.application.testOnlyLoginRoutePrefixes.contains(where: { path.hasPrefix($0) })
        {
            return .loginOnly
        }
        return nil
    }

    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        guard let routeClass = Self.classify(request: request) else {
            // Boot refuses to start with an unclassified route registered
            // (`assertAllRoutesClassified`), so this is a request for a path
            // that matches no route at all — or a gap in that assertion.
            // Either way: default deny.
            let route = request.secretSafeLogPath
            request.logger.error(
                "Request for unclassified path denied",
                metadata: [
                    "http.route": .string(route),
                    "path": .string(route),
                ])
            throw Abort(.forbidden, reason: "Insufficient permissions for this operation")
        }

        if case .isPublic = routeClass {
            return try await next.respond(to: request)
        }

        // The acting principal: a session/API-key user, or the machine
        // principal a JWT-SVID resolved to (issue #495).
        guard request.actingPrincipal != nil else {
            throw Abort(.unauthorized, reason: "User not authenticated")
        }

        switch routeClass {
        case .isPublic:
            fatalError("unreachable: handled above")
        case .personOnly:
            if request.auth.get(User.self) == nil {
                throw Abort(.forbidden, reason: Self.userPrincipalRequiredReason)
            }
            return try await next.respond(to: request)
        case .loginOnly:
            return try await Self.respondToPrincipal(request, chainingTo: next)
        case .handlerChecked:
            let response = try await Self.respondToPrincipal(request, chainingTo: next)
            try Self.assertHandlerEvaluated(request: request, response: response)
            return response
        }
    }

    /// Runs the handler, answering `403` where it answers `401` to a workload
    /// credential (STR-410).
    ///
    /// A handler about a person may open with `req.auth.require(User.self)`,
    /// or reach a helper that does, and a missing user there is a `401`. For a request that
    /// presented a verified JWT-SVID that is the wrong answer: the credential
    /// was accepted, so a client that reacts to `401` by fetching a fresh token
    /// retries forever. What is true is that the endpoint needs a user, which
    /// is a `403`, the same answer the `.personOnly` class gives.
    ///
    /// Decided here rather than at each handler so that a new handler cannot
    /// bring the `401` back.
    private static func respondToPrincipal(
        _ request: Request, chainingTo next: AsyncResponder
    ) async throws -> Response {
        do {
            return try await next.respond(to: request)
        } catch let error as any AbortError where error.status == .unauthorized && request.isWorkloadAuthenticated {
            throw Abort(.forbidden, reason: userPrincipalRequiredReason)
        }
    }

    private static let userPrincipalRequiredReason =
        "This endpoint is only available to user principals, not workload credentials"

    /// The structural backstop for handler-checked routes: a request that
    /// succeeded without any evaluator decision is a handler that forgot its
    /// authorization check. Under `.testing` that is a hard 500 so
    /// the test suite catches it on the spot; in production it serves (the
    /// handler already ran — denying now would not undo it) but logs at error
    /// level so it cannot pass unnoticed.
    ///
    /// Reads are asserted too (STR-410): a list that filters on membership, or
    /// a read that returns a row nobody decided, is the defect #870 and STR-113
    /// kept finding by hand. A list scoped through `canFilter` or
    /// `ProjectVisibility` counts as decided when it matches no rows; a read
    /// that needs no decision says so with `markUndecidedRead()`. A WebSocket
    /// counts as served, so its handler must decide before the upgrade.
    private static func assertHandlerEvaluated(request: Request, response: Response) throws {
        guard request.method != .OPTIONS else { return }
        guard response.status.code < 400 else { return }
        guard !request.iamAuthState.decisionEvaluated.withLockedValue({ $0 }) else { return }

        let route = request.secretSafeLogPath
        request.logger.error(
            "Handler served without an authorization decision",
            metadata: [
                "http.route": .string(route),
                "path": .string(route),
                "method": .string(request.method.rawValue),
            ])
        if request.application.environment == .testing {
            throw Abort(
                .internalServerError,
                reason: "Handler for \(request.method.rawValue) \(request.url.path) evaluated no authorization decision"
            )
        }
    }
}

extension Application {
    private struct TestOnlyLoginRoutePrefixesKey: StorageKey {
        typealias Value = [String]
    }

    /// Test-only: prefixes of ad-hoc routes a test registers after boot,
    /// treated as `loginOnly` by `AuthorizationMiddleware`. Consulted only
    /// under `.testing`; a no-op everywhere else.
    var testOnlyLoginRoutePrefixes: [String] {
        get { storage[TestOnlyLoginRoutePrefixesKey.self] ?? [] }
        set { setStorageValue(TestOnlyLoginRoutePrefixesKey.self, to: newValue) }
    }

    /// Fail boot if any registered route escapes `AuthorizationMiddleware`'s
    /// classification — the property that makes the middleware *structurally*
    /// default-deny: an endpoint cannot ship without an explicit decision
    /// about who may reach it.
    ///
    /// Route patterns are rendered with `:param`/`*`/`**` placeholders; the
    /// classifier only tests constant leading segments, so patterns classify
    /// exactly like the concrete paths they match.
    func assertAllRoutesClassified() throws {
        var unclassified: [String] = []
        for route in routes.all {
            let path =
                "/"
                + route.path.map { component -> String in
                    switch component {
                    case .constant(let constant): return constant
                    case .parameter(let name): return ":\(name)"
                    case .anything: return "*"
                    case .catchall: return "**"
                    }
                }.joined(separator: "/")
            if AuthorizationMiddleware.classify(path: path) == nil {
                unclassified.append("\(route.method.rawValue) \(path)")
            }
        }
        guard unclassified.isEmpty else {
            throw Abort(
                .internalServerError,
                reason: "Routes registered without an authorization classification: "
                    + unclassified.sorted().joined(separator: ", ")
                    + " — add them to AuthorizationMiddleware's route classes"
            )
        }
    }
}

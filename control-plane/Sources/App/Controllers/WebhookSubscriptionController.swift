import Fluent
import Foundation
import Vapor

/// User-managed webhook subscriptions (issue #559).
///
/// Org-scoped subscription management. Reads decide `webhook:read` and mutations
/// `webhook:manage`, both on the organization (STR-410):
/// - `GET/POST  /api/organizations/:organizationID/webhooks`
/// - `GET/PUT/DELETE /api/organizations/:organizationID/webhooks/:webhookID`
/// - `POST .../:webhookID/rotate-secret` — new signing secret, shown once.
/// - `POST .../:webhookID/test` — enqueue a `webhook.test` delivery.
/// - `GET  .../:webhookID/deliveries` — recent delivery history.
/// - `POST .../:webhookID/deliveries/:deliveryID/redeliver` — re-enqueue one.
struct WebhookSubscriptionController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let webhooks = routes.grouped("api", "organizations", ":organizationID", "webhooks")
        webhooks.get(use: list)
        webhooks.post(use: create)
        webhooks.group(":webhookID") { webhook in
            webhook.get(use: get)
            webhook.put(use: update)
            webhook.delete(use: delete)
            webhook.post("rotate-secret", use: rotateSecret)
            webhook.post("test", use: sendTestEvent)
            webhook.get("deliveries", use: listDeliveries)
            webhook.post("deliveries", ":deliveryID", "redeliver", use: redeliver)
        }
    }

    // MARK: - CRUD

    func list(req: Request) async throws -> [WebhookSubscriptionResponse] {
        let organizationID = try await authorizedOrganizationID("webhook:read", on: req)

        let subscriptions = try await WebhookSubscription.query(on: req.db)
            .filter(\.$organization.$id == organizationID)
            .sort(\.$createdAt)
            .all()
        return subscriptions.map(WebhookSubscriptionResponse.init(from:))
    }

    func create(req: Request) async throws -> Response {
        let organizationID = try await authorizedOrganizationID("webhook:manage", on: req)
        let user = try req.requireActingUser("Creating a webhook subscription")

        let request = try req.content.decodeValidated(CreateWebhookSubscriptionRequest.self)
        try await validateTargetURL(request.url, on: req)
        let eventTypes = try parseEventTypes(request.eventTypes)
        if let projectID = request.projectId {
            try await validateProjectScope(projectID, organizationID: organizationID, on: req.db)
        }

        let secret = WebhookSubscription.generateSigningSecret()
        let subscription = WebhookSubscription(
            organizationID: organizationID,
            projectID: request.projectId,
            name: request.name,
            url: request.url,
            eventTypes: eventTypes,
            signingSecret: try req.secretsEncryption.encrypt(secret),
            createdByID: try user.requireID()
        )
        try await req.db.transaction { db in
            // A second subscription that wants the same events at the same URL
            // would make the receiver get each of them twice.
            guard try await Organization.lockRow(organizationID, on: db) else {
                throw Abort(.notFound, reason: "Organization not found")
            }
            let existing = try await WebhookSubscription.query(on: db)
                .filter(\.$organization.$id == organizationID)
                .filter(\.$url == request.url)
                .all()
            guard
                !existing.contains(where: {
                    $0.$project.id == request.projectId && $0.eventTypes == subscription.eventTypes
                })
            else {
                throw Abort(.conflict, reason: "A webhook for the same events and URL already exists")
            }
            try await subscription.save(on: db)
        }

        let body = WebhookSubscriptionWithSecretResponse(
            subscription: WebhookSubscriptionResponse(from: subscription),
            signingSecret: secret)
        let response = Response(status: .created)
        try response.content.encode(body)
        return response
    }

    func get(req: Request) async throws -> WebhookSubscriptionResponse {
        let subscription = try await authorizedSubscription("webhook:read", on: req)
        return WebhookSubscriptionResponse(from: subscription)
    }

    func update(req: Request) async throws -> WebhookSubscriptionResponse {
        let subscription = try await authorizedSubscription("webhook:manage", on: req)

        let request = try req.content.decodeValidated(UpdateWebhookSubscriptionRequest.self)
        if let name = request.name {
            subscription.name = name
        }
        if let url = request.url {
            try await validateTargetURL(url, on: req)
            subscription.url = url
        }
        if let eventTypes = request.eventTypes {
            subscription.eventTypesArray = try parseEventTypes(eventTypes)
        }
        if let isActive = request.isActive {
            subscription.isActive = isActive
            // Re-activating clears the failure bookkeeping so the auto-disable
            // window restarts from scratch instead of immediately re-tripping.
            if isActive {
                subscription.disabledReason = nil
                subscription.failingSince = nil
            }
        }
        try await subscription.save(on: req.db)
        return WebhookSubscriptionResponse(from: subscription)
    }

    func delete(req: Request) async throws -> HTTPStatus {
        let subscription = try await authorizedSubscription("webhook:manage", on: req)

        try await subscription.delete(on: req.db)
        return .noContent
    }

    // MARK: - Secret rotation

    func rotateSecret(req: Request) async throws -> WebhookSubscriptionWithSecretResponse {
        let subscription = try await authorizedSubscription("webhook:manage", on: req)

        let secret = WebhookSubscription.generateSigningSecret()
        subscription.signingSecret = try req.secretsEncryption.encrypt(secret)
        try await subscription.save(on: req.db)

        return WebhookSubscriptionWithSecretResponse(
            subscription: WebhookSubscriptionResponse(from: subscription),
            signingSecret: secret)
    }

    // MARK: - Test event

    /// Enqueue a `webhook.test` delivery for exactly this subscription,
    /// bypassing its event-type selection — the point is proving the endpoint
    /// plus signature verification end to end.
    func sendTestEvent(req: Request) async throws -> WebhookDeliveryResponse {
        let subscription = try await authorizedSubscription("webhook:manage", on: req)
        guard subscription.isActive else {
            throw Abort(.conflict, reason: "Subscription is disabled")
        }

        let event = WebhookEvent(
            type: .webhookTest,
            organizationID: subscription.$organization.id,
            projectID: subscription.$project.id,
            data: [
                "message": .string("Test event from Strato"),
                "subscriptionId": .string(try subscription.requireID().uuidString),
            ])
        let subscriptionID = try subscription.requireID()
        let payload = try event.encodedPayload()
        return try await req.db.transaction { tx in
            let delivery = WebhookDelivery(
                subscriptionID: subscriptionID,
                eventID: event.id,
                eventType: event.type,
                payload: payload)
            try await WebhookOutbox.enqueue([delivery], on: tx)
            guard let persisted = try await WebhookDelivery.find(delivery.requireID(), on: tx) else {
                throw Abort(.internalServerError, reason: "Enqueued webhook delivery disappeared")
            }
            return WebhookDeliveryResponse(from: persisted)
        }
    }

    // MARK: - Delivery history

    /// Delivery rows carry frozen event payloads (resource names, error
    /// strings, quota numbers) from *any* project in the organization (PR #668
    /// review), which is one of the reasons `webhook:read` is an admin action.
    func listDeliveries(req: Request) async throws -> [WebhookDeliveryResponse] {
        let subscription = try await authorizedSubscription("webhook:read", on: req)

        let limit = try req.intQuery("limit", default: 50, in: 1...200)
        let deliveries = try await WebhookDelivery.query(on: req.db)
            .filter(\.$subscription.$id == subscription.requireID())
            // A ceiling drop changes an old row. Sort by its latest transition
            // so that verdict is visible within the bounded history page instead
            // of remaining behind thousands of newer pending rows.
            .sort(\.$updatedAt, .sql(unsafeRaw: "DESC NULLS LAST"))
            .sort(\.$createdAt, .descending)
            .limit(limit)
            .all()
        return deliveries.map(WebhookDeliveryResponse.init(from:))
    }

    func redeliver(req: Request) async throws -> WebhookDeliveryResponse {
        let subscription = try await authorizedSubscription("webhook:manage", on: req)
        guard subscription.isActive else {
            throw Abort(.conflict, reason: "Subscription is disabled")
        }

        guard let raw = req.parameters.get("deliveryID"), let deliveryID = UUID(uuidString: raw)
        else {
            throw Abort(.badRequest, reason: "Invalid delivery ID")
        }
        let subscriptionID = try subscription.requireID()
        return try await req.db.transaction { tx in
            try await WebhookOutbox.lockSubscriptions([subscriptionID], on: tx)
            guard
                let currentSubscription = try await WebhookSubscription.find(subscriptionID, on: tx),
                currentSubscription.isActive
            else {
                throw Abort(.conflict, reason: "Subscription is disabled")
            }
            guard
                let delivery = try await WebhookDelivery.query(on: tx)
                    .filter(\.$id == deliveryID)
                    .filter(\.$subscription.$id == subscriptionID)
                    .first()
            else {
                throw Abort(.notFound, reason: "Delivery not found")
            }
            guard delivery.statusValue != .pending else {
                throw Abort(.conflict, reason: "Delivery is already pending")
            }

            let requeuedAt = Date()
            delivery.status = WebhookDeliveryStatus.pending.rawValue
            delivery.attempts = 0
            delivery.nextAttemptAt = requeuedAt
            // `created_at` is the pending-queue ordering timestamp during the
            // compatibility rollout. Refresh it when terminal work re-enters
            // the queue so a later ceiling pass does not immediately shed the
            // redelivery as the oldest pending row. `enqueued_at` remains the
            // immutable timestamp returned by the delivery API.
            delivery.enqueuedAt = delivery.enqueuedAt ?? delivery.createdAt
            delivery.createdAt = requeuedAt
            delivery.claimedUntil = nil
            delivery.lastAttemptAt = nil
            delivery.responseStatus = nil
            delivery.lastError = nil
            delivery.deliveredAt = nil
            try await delivery.save(on: tx)
            try await WebhookOutbox.enforcePendingCeiling(
                for: [subscriptionID], protecting: deliveryID, on: tx)
            guard let persisted = try await WebhookDelivery.find(deliveryID, on: tx) else {
                throw Abort(.internalServerError, reason: "Redelivered webhook delivery disappeared")
            }
            return WebhookDeliveryResponse(from: persisted)
        }
    }

    // MARK: - Helpers

    private func requireOrganizationID(_ req: Request) throws -> UUID {
        guard let raw = req.parameters.get("organizationID"), let id = UUID(uuidString: raw) else {
            throw Abort(.badRequest, reason: "Invalid organization ID")
        }
        return id
    }

    /// The path's organization, once the caller may `action` on it.
    private func authorizedOrganizationID(_ action: String, on req: Request) async throws -> UUID {
        let organizationID = try requireOrganizationID(req)
        try await OrganizationAccessService.requireOrganizationAction(
            action, organizationID: organizationID, on: req)
        return organizationID
    }

    /// The path's subscription, once the caller may `action` on its
    /// organization. Authorizing first keeps a refused caller from telling a
    /// real subscription id from a made-up one.
    private func authorizedSubscription(_ action: String, on req: Request) async throws -> WebhookSubscription {
        let organizationID = try await authorizedOrganizationID(action, on: req)
        guard let raw = req.parameters.get("webhookID"), let id = UUID(uuidString: raw) else {
            throw Abort(.badRequest, reason: "Invalid webhook ID")
        }
        guard
            let subscription = try await WebhookSubscription.query(on: req.db)
                .filter(\.$id == id)
                .filter(\.$organization.$id == organizationID)
                .first()
        else {
            throw Abort(.notFound, reason: "Webhook subscription not found")
        }
        return subscription
    }

    /// The scheme check is a fast client error; the SSRF guard rejects hosts
    /// resolving to non-public addresses. The delivery sweep re-validates at
    /// POST time, covering later DNS changes.
    private func validateTargetURL(_ urlString: String, on req: Request) async throws {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https", url.host != nil
        else {
            throw Abort(.badRequest, reason: "Webhook URL must be a valid http or https URL")
        }
        do {
            try await SSRFGuard.validate(
                url: url,
                configuration: req.controlPlaneConfiguration,
                environment: req.application.environment,
                on: req.application.threadPool)
        } catch let error as SSRFGuard.BlockedHostError {
            throw Abort(.badRequest, reason: error.reason)
        }
    }

    private func parseEventTypes(_ raw: [String]?) throws -> [WebhookEventType] {
        guard let raw else { return [] }
        return try raw.map { value in
            guard let type = WebhookEventType(rawValue: value),
                WebhookEventType.subscribable.contains(type)
            else {
                throw Abort(.badRequest, reason: "Unknown event type '\(value)'")
            }
            return type
        }
    }

    private func validateProjectScope(
        _ projectID: UUID, organizationID: UUID, on db: Database
    ) async throws {
        guard let project = try await Project.find(projectID, on: db),
            try await project.getRootOrganizationId(on: db) == organizationID
        else {
            throw Abort(.badRequest, reason: "Project does not belong to this organization")
        }
    }
}

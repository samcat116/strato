import Fluent
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Concurrency coverage for the device-approval transition (#1496) and
/// refresh-token rotation (#1497).
///
/// Every race here is staged with a database barrier rather than timing: the
/// test body takes the contested row's lock in a transaction of its own, starts
/// the competing requests, waits until PostgreSQL shows each of them queued on
/// that lock — so each has already done its unlocked reads, which is the stale
/// state the bugs came from — and only then lets them through. Each request
/// runs on its own pooled connection.
extension OAuthDeviceFlowTests {

    private actor Latch {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func signal() {
            open = true
            for waiter in waiters { waiter.resume() }
            waiters.removeAll()
        }

        func wait() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    // MARK: - Harness

    private struct WaiterCount: Decodable { let count: Int }

    /// `withTestApp` with room in the pool for the parked lock holder, the
    /// competing requests and the lock-wait poll to each hold a connection at
    /// once, even when they all land on one event loop.
    private func withRaceApp(_ test: (Application) async throws -> Void) async throws {
        let app = try await Application.makeForTesting(maxConnectionsPerEventLoop: 4)
        do {
            try await configure(app)
            app.guardrailAnalyzer = PermissiveGuardrailAnalyzer()
            try await test(app)
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    /// Holds `table`'s row `id` locked while `contenders` start, waits until
    /// `expectedWaiters` backends are queued on that lock, runs `whileLocked`
    /// inside the holding transaction, then commits and returns the
    /// contenders' results.
    ///
    /// The holder is always released, whatever throws, so a failure can't
    /// leave a transaction parked on a pooled connection and hang shutdown.
    private func race<Result: Sendable>(
        _ app: Application,
        table: String,
        id: UUID,
        expectedWaiters: Int,
        whileLocked: @escaping @Sendable (any SQLDatabase) async throws -> Void = { _ in },
        contenders: [@Sendable () async throws -> Result]
    ) async throws -> [Result] {
        let locked = Latch()
        let release = Latch()

        let holder = Task {
            do {
                try await app.db.transaction { db in
                    let sql = try #require(db as? any SQLDatabase)
                    try await sql.raw("SELECT id FROM \(ident: table) WHERE id = \(bind: id) FOR UPDATE").run()
                    await locked.signal()
                    await release.wait()
                    try await whileLocked(sql)
                }
            } catch {
                await locked.signal()
                throw error
            }
        }

        await locked.wait()
        let tasks = contenders.map { contender in Task { try await contender() } }

        let sql = try #require(app.db as? any SQLDatabase)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while true {
            let waiters = try? await sql.raw(
                """
                SELECT COUNT(*)::int AS count FROM pg_stat_activity
                WHERE datname = current_database()
                  AND wait_event_type = 'Lock'
                  AND query ILIKE \(bind: "%\(table)%")
                """
            ).first(decoding: WaiterCount.self)
            if let waiters, waiters.count >= expectedWaiters { break }
            if ContinuousClock.now > deadline {
                Issue.record("Only \(waiters?.count ?? 0) of \(expectedWaiters) requests queued on the \(table) lock")
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }

        await release.signal()
        try await holder.value
        var results: [Result] = []
        for task in tasks {
            results.append(try await task.value)
        }
        return results
    }

    // MARK: - Request helpers

    private func approve(
        _ app: Application,
        userCode: String,
        apiKey: String,
        restriction: CredentialRestrictionPayload?
    ) async throws -> HTTPStatus {
        var status: HTTPStatus = .internalServerError
        try await app.test(
            .POST, "/api/oauth/device/\(userCode)/approve",
            beforeRequest: { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: apiKey)
                try req.content.encode(
                    OAuthController.ApproveDeviceRequest(restriction: restriction), as: .json)
            }
        ) { res async in
            status = res.status
        }
        return status
    }

    private func deny(_ app: Application, userCode: String, apiKey: String) async throws -> HTTPStatus {
        var status: HTTPStatus = .internalServerError
        try await app.test(
            .POST, "/api/oauth/device/\(userCode)/deny",
            beforeRequest: { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: apiKey)
            }
        ) { res async in
            status = res.status
        }
        return status
    }

    private func revoke(_ app: Application, token: String) async throws -> HTTPStatus {
        var status: HTTPStatus = .internalServerError
        try await app.test(
            .POST, "/oauth/revoke",
            beforeRequest: { req in
                try req.content.encode(OAuthController.RevokeRequest(token: token), as: .urlEncodedForm)
            }
        ) { res async in
            status = res.status
        }
        return status
    }

    private func revokeFromSettings(_ app: Application, sessionID: UUID, apiKey: String) async throws -> HTTPStatus {
        var status: HTTPStatus = .internalServerError
        try await app.test(
            .DELETE, "/api/oauth/sessions/\(sessionID)",
            beforeRequest: { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: apiKey)
            }
        ) { res async in
            status = res.status
        }
        return status
    }

    private func authenticates(_ app: Application, accessToken: String) async throws -> Bool {
        var status: HTTPStatus = .internalServerError
        try await app.test(
            .GET, "/api/oauth/sessions",
            beforeRequest: { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: accessToken)
            }
        ) { res async in
            status = res.status
        }
        return status == .ok
    }

    private func authorization(_ deviceCode: String, on db: Database) async throws -> DeviceAuthorization {
        try #require(try await DeviceAuthorization.findByDeviceCode(deviceCode, on: db))
    }

    /// Runs the whole device flow and returns the issued pair and its session.
    private func signedInSession(
        _ app: Application,
        apiKey: String
    ) async throws -> (token: TokenResponse, sessionID: UUID) {
        let start = try await startDeviceFlow(app)
        #expect(try await approve(app, userCode: start.userCode, apiKey: apiKey, restriction: nil) == .ok)
        try await resetPollTimer(deviceCode: start.deviceCode, on: app.db)
        let (_, issuedToken, _) = try await pollToken(app, deviceCode: start.deviceCode)
        let token = try #require(issuedToken)
        let session = try #require(
            try await CLISession.query(on: app.db)
                .filter(\.$refreshTokenHash == CLISession.hashToken(token.refreshToken))
                .first())
        return (token, try session.requireID())
    }

    private func reloadSession(_ id: UUID, on db: Database) async throws -> CLISession {
        try #require(try await CLISession.find(id, on: db))
    }

    // MARK: - Device approval (#1496)

    @Test("A delayed approval cannot reopen a device code redeemed while it waited")
    func testDelayedApprovalAfterRedemption() async throws {
        try await withRaceApp { app in
            let late = try await createTestUser(on: app.db, username: "lateapprover")
            let lateKey = try await late.generateAPIKey(on: app.db)
            let first = try await createTestUser(on: app.db, username: "firstapprover")
            let firstID = try first.requireID()
            let start = try await startDeviceFlow(app)
            let authorizationID = try await authorization(start.deviceCode, on: app.db).requireID()

            // The late approval reads the pending row, then waits. While it
            // waits, the first approval lands and the CLI redeems it — written
            // here as the two status transitions those requests make, since
            // the real requests would queue on the same lock.
            let statuses = try await race(
                app,
                table: DeviceAuthorization.schema,
                id: authorizationID,
                expectedWaiters: 1,
                whileLocked: { sql in
                    try await sql.raw(
                        """
                        UPDATE oauth_device_authorizations
                        SET status = 'approved', user_id = \(bind: firstID)
                        WHERE id = \(bind: authorizationID)
                        """
                    ).run()
                    try await sql.raw(
                        """
                        UPDATE oauth_device_authorizations SET status = 'redeemed'
                        WHERE id = \(bind: authorizationID) AND status = 'approved'
                        """
                    ).run()
                },
                contenders: [
                    { @Sendable in
                        try await self.approve(app, userCode: start.userCode, apiKey: lateKey, restriction: nil)
                    }
                ])

            #expect(statuses == [.notFound])
            let after = try await authorization(start.deviceCode, on: app.db)
            #expect(after.status == DeviceAuthorization.Status.redeemed.rawValue)
            #expect(after.$user.id == firstID)

            try await resetPollTimer(deviceCode: start.deviceCode, on: app.db)
            let (status, token, errorCode) = try await pollToken(app, deviceCode: start.deviceCode)
            #expect(status == .badRequest)
            #expect(token == nil)
            #expect(errorCode == "invalid_grant")
            #expect(try await CLISession.query(on: app.db).count() == 0)
        }
    }

    @Test("Competing approvals: one wins, and its approver and restriction are what get redeemed")
    func testCompetingApprovals() async throws {
        try await withRaceApp { app in
            let reader = try await createTestUser(on: app.db, username: "readerapprover")
            let readerKey = try await reader.generateAPIKey(on: app.db)
            let admin = try await createTestUser(on: app.db, username: "fullapprover")
            let adminKey = try await admin.generateAPIKey(on: app.db)
            let start = try await startDeviceFlow(app)
            let authorizationID = try await authorization(start.deviceCode, on: app.db).requireID()

            let statuses = try await race(
                app,
                table: DeviceAuthorization.schema,
                id: authorizationID,
                expectedWaiters: 2,
                contenders: [
                    { @Sendable in
                        try await self.approve(
                            app, userCode: start.userCode, apiKey: readerKey,
                            restriction: CredentialRestrictionPayload(.readOnly))
                    },
                    { @Sendable in
                        try await self.approve(app, userCode: start.userCode, apiKey: adminKey, restriction: nil)
                    },
                ])

            #expect(statuses.filter { $0 == .ok }.count == 1)
            #expect(statuses.filter { $0 == .notFound }.count == 1)
            let readerWon = statuses[0] == .ok
            let winnerID = try (readerWon ? reader : admin).requireID()
            let winnerRestriction: CredentialRestriction = readerWon ? .readOnly : .unrestricted

            // The stored approval is the winner's whole, not a mix of both.
            let approved = try await authorization(start.deviceCode, on: app.db)
            #expect(approved.status == DeviceAuthorization.Status.approved.rawValue)
            #expect(approved.$user.id == winnerID)
            #expect(approved.restriction == winnerRestriction)

            try await resetPollTimer(deviceCode: start.deviceCode, on: app.db)
            let (status, _, _) = try await pollToken(app, deviceCode: start.deviceCode)
            #expect(status == .ok)
            try await resetPollTimer(deviceCode: start.deviceCode, on: app.db)
            let (replayStatus, _, replayError) = try await pollToken(app, deviceCode: start.deviceCode)
            #expect(replayStatus == .badRequest)
            #expect(replayError == "invalid_grant")

            let sessions = try await CLISession.query(on: app.db).all()
            #expect(sessions.count == 1)
            #expect(sessions.first?.$user.id == winnerID)
            #expect(sessions.first?.restriction == winnerRestriction)
        }
    }

    @Test("Approval racing denial ends in exactly one terminal state")
    func testApprovalRacingDenial() async throws {
        try await withRaceApp { app in
            let user = try await createTestUser(on: app.db)
            let apiKey = try await user.generateAPIKey(on: app.db)
            let start = try await startDeviceFlow(app)
            let authorizationID = try await authorization(start.deviceCode, on: app.db).requireID()

            let statuses = try await race(
                app,
                table: DeviceAuthorization.schema,
                id: authorizationID,
                expectedWaiters: 2,
                contenders: [
                    { @Sendable in
                        try await self.approve(app, userCode: start.userCode, apiKey: apiKey, restriction: nil)
                    },
                    { @Sendable in try await self.deny(app, userCode: start.userCode, apiKey: apiKey) },
                ])

            #expect(statuses.filter { $0 == .ok }.count == 1)
            #expect(statuses.filter { $0 == .notFound }.count == 1)
            let approvalWon = statuses[0] == .ok

            let settled = try await authorization(start.deviceCode, on: app.db)
            try await resetPollTimer(deviceCode: start.deviceCode, on: app.db)
            let (status, _, errorCode) = try await pollToken(app, deviceCode: start.deviceCode)
            if approvalWon {
                #expect(settled.status == DeviceAuthorization.Status.approved.rawValue)
                #expect(status == .ok)
                #expect(try await CLISession.query(on: app.db).count() == 1)
            } else {
                #expect(settled.status == DeviceAuthorization.Status.denied.rawValue)
                #expect(settled.$user.id == nil)
                #expect(errorCode == "access_denied")
                #expect(try await CLISession.query(on: app.db).count() == 0)
            }
        }
    }

    @Test("An approval held up past the code's expiry is refused")
    func testApprovalPausedAcrossExpiry() async throws {
        try await withRaceApp { app in
            let user = try await createTestUser(on: app.db)
            let apiKey = try await user.generateAPIKey(on: app.db)
            let start = try await startDeviceFlow(app)
            let authorizationID = try await authorization(start.deviceCode, on: app.db).requireID()

            // The approval read an unexpired row; the code runs out while it
            // waits.
            let expiredAt = Date().addingTimeInterval(-1)
            let statuses = try await race(
                app,
                table: DeviceAuthorization.schema,
                id: authorizationID,
                expectedWaiters: 1,
                whileLocked: { sql in
                    try await sql.raw(
                        """
                        UPDATE oauth_device_authorizations SET expires_at = \(bind: expiredAt)
                        WHERE id = \(bind: authorizationID)
                        """
                    ).run()
                },
                contenders: [
                    { @Sendable in
                        try await self.approve(app, userCode: start.userCode, apiKey: apiKey, restriction: nil)
                    }
                ])

            #expect(statuses == [.notFound])
            let after = try await authorization(start.deviceCode, on: app.db)
            #expect(after.status == DeviceAuthorization.Status.pending.rawValue)
            #expect(after.$user.id == nil)

            let (_, _, errorCode) = try await pollToken(app, deviceCode: start.deviceCode)
            #expect(errorCode == "expired_token")
            #expect(try await CLISession.query(on: app.db).count() == 0)
        }
    }

    // MARK: - Refresh rotation (#1497)

    @Test("Simultaneous refreshes of one token: one rotation, and the duplicate is treated as replay")
    func testSimultaneousRefreshes() async throws {
        try await withRaceApp { app in
            let user = try await createTestUser(on: app.db)
            let apiKey = try await user.generateAPIKey(on: app.db)
            let (issued, sessionID) = try await signedInSession(app, apiKey: apiKey)

            let results = try await race(
                app,
                table: CLISession.schema,
                id: sessionID,
                expectedWaiters: 2,
                contenders: [
                    { @Sendable in try await self.refreshToken(app, refreshToken: issued.refreshToken) },
                    { @Sendable in try await self.refreshToken(app, refreshToken: issued.refreshToken) },
                ])

            let winners = results.compactMap { $0.0 == .ok ? $0.1 : nil }
            #expect(winners.count == 1)
            #expect(results.filter { $0.0 == .badRequest && $0.2 == "invalid_grant" }.count == 1)
            let winner = try #require(winners.first)

            // The stored pair is the one the winner was handed, never a
            // second rotation written over it, and the duplicate revoked the
            // session as a reused refresh token.
            let session = try await reloadSession(sessionID, on: app.db)
            #expect(session.refreshTokenHash == CLISession.hashToken(winner.refreshToken))
            #expect(session.accessTokenHash == CLISession.hashToken(winner.accessToken))
            #expect(session.previousRefreshTokenHash == CLISession.hashToken(issued.refreshToken))
            #expect(session.isRevoked)

            #expect(try await authenticates(app, accessToken: winner.accessToken) == false)
            let (afterStatus, _, afterError) = try await refreshToken(app, refreshToken: winner.refreshToken)
            #expect(afterStatus == .badRequest)
            #expect(afterError == "invalid_grant")
        }
    }

    @Test("A refresh racing a replay of the rotated-out token never leaves a live overwritten pair")
    func testRefreshRacingReplay() async throws {
        try await withRaceApp { app in
            let user = try await createTestUser(on: app.db)
            let apiKey = try await user.generateAPIKey(on: app.db)
            let (original, sessionID) = try await signedInSession(app, apiKey: apiKey)
            let (_, rotatedToken, _) = try await refreshToken(app, refreshToken: original.refreshToken)
            let rotated = try #require(rotatedToken)

            let results = try await race(
                app,
                table: CLISession.schema,
                id: sessionID,
                expectedWaiters: 2,
                contenders: [
                    { @Sendable in try await self.refreshToken(app, refreshToken: rotated.refreshToken) },
                    { @Sendable in try await self.refreshToken(app, refreshToken: original.refreshToken) },
                ])

            let (refreshStatus, refreshed, _) = results[0]
            let (replayStatus, _, replayError) = results[1]
            #expect(replayStatus == .badRequest)
            #expect(replayError == "invalid_grant")

            let session = try await reloadSession(sessionID, on: app.db)
            if refreshStatus == .ok {
                // The refresh went first, so the replayed token was two
                // rotations old by the time it was checked.
                let pair = try #require(refreshed)
                #expect(!session.isRevoked)
                #expect(session.refreshTokenHash == CLISession.hashToken(pair.refreshToken))
                #expect(try await authenticates(app, accessToken: pair.accessToken))
            } else {
                // The replay went first and revoked the session under the
                // refresh.
                #expect(session.isRevoked)
                #expect(session.refreshTokenHash == CLISession.hashToken(rotated.refreshToken))
            }
        }
    }

    @Test("A refresh racing POST /oauth/revoke leaves the session revoked")
    func testRefreshRacingTokenRevocation() async throws {
        try await withRaceApp { app in
            let user = try await createTestUser(on: app.db)
            let apiKey = try await user.generateAPIKey(on: app.db)
            let (issued, sessionID) = try await signedInSession(app, apiKey: apiKey)

            // `logout` revokes with the refresh token it holds, which a
            // concurrent refresh may rotate out from under it.
            let results = try await race(
                app,
                table: CLISession.schema,
                id: sessionID,
                expectedWaiters: 2,
                contenders: [
                    { @Sendable () async throws -> (HTTPStatus, TokenResponse?) in
                        let (status, token, _) = try await self.refreshToken(app, refreshToken: issued.refreshToken)
                        return (status, token)
                    },
                    { @Sendable () async throws -> (HTTPStatus, TokenResponse?) in
                        (try await self.revoke(app, token: issued.refreshToken), nil)
                    },
                ])

            #expect(results[1].0 == .ok)
            try await expectRevokedWhicheverWon(app, sessionID: sessionID, refresh: results[0])
        }
    }

    @Test("A refresh racing Settings revocation leaves the session revoked")
    func testRefreshRacingSettingsRevocation() async throws {
        try await withRaceApp { app in
            let user = try await createTestUser(on: app.db)
            let apiKey = try await user.generateAPIKey(on: app.db)
            let (issued, sessionID) = try await signedInSession(app, apiKey: apiKey)

            let results = try await race(
                app,
                table: CLISession.schema,
                id: sessionID,
                expectedWaiters: 2,
                contenders: [
                    { @Sendable () async throws -> (HTTPStatus, TokenResponse?) in
                        let (status, token, _) = try await self.refreshToken(app, refreshToken: issued.refreshToken)
                        return (status, token)
                    },
                    { @Sendable () async throws -> (HTTPStatus, TokenResponse?) in
                        (try await self.revokeFromSettings(app, sessionID: sessionID, apiKey: apiKey), nil)
                    },
                ])

            #expect(results[1].0 == .noContent)
            try await expectRevokedWhicheverWon(app, sessionID: sessionID, refresh: results[0])
        }
    }

    /// Whichever of a refresh and a revocation ran first, the session ends
    /// revoked, and a pair the refresh may have handed out is dead with it.
    private func expectRevokedWhicheverWon(
        _ app: Application,
        sessionID: UUID,
        refresh: (HTTPStatus, TokenResponse?)
    ) async throws {
        let session = try await reloadSession(sessionID, on: app.db)
        #expect(session.isRevoked)
        if refresh.0 == .ok {
            let pair = try #require(refresh.1)
            #expect(session.refreshTokenHash == CLISession.hashToken(pair.refreshToken))
            #expect(try await authenticates(app, accessToken: pair.accessToken) == false)
            let (status, _, errorCode) = try await refreshToken(app, refreshToken: pair.refreshToken)
            #expect(status == .badRequest)
            #expect(errorCode == "invalid_grant")
        } else {
            #expect(refresh.0 == .badRequest)
        }
    }
}

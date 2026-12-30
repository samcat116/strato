import Foundation
import Vapor

@testable import App

extension User {
    /// The cookies of a browser in which this user is signed in.
    package func browserCookies(on app: Application) async throws -> HTTPCookies {
        var data = SessionData()
        data["_UserSession"] = try requireID().uuidString
        data[UserSecurityMiddleware.sessionEpochKey] = String(sessionEpoch)
        let session = try await app.sessions.driver.createSession(
            data, for: Request(application: app, on: app.eventLoopGroup.any())
        ).get()
        var cookies = HTTPCookies()
        cookies["vapor-session"] = HTTPCookies.Value(string: session.string)
        return cookies
    }
}

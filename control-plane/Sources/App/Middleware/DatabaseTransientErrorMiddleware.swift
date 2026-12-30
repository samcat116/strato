import Vapor

/// Turns database errors that a request can run into through no fault of the
/// server into an answer that says what to do. Without this they are a 500.
///
/// Confirmed PostgreSQL aborts become a 503 even on paths that do not yet opt
/// into transaction retries. This middleware never replays an HTTP handler: it
/// may have performed an external effect before reaching the failed statement.
///
/// A handler checks for a duplicate before it writes, but of two identical
/// requests both can pass that check. The unique key then refuses the second
/// one, which gets the 409 it would have got a moment later.
///
/// PostgreSQL also refuses text with a NUL character, wherever it came in.
/// Every endpoint takes text, so the 400 for it is made here.
struct DatabaseTransientErrorMiddleware: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        do {
            return try await next.respond(to: request)
        } catch {
            if let failure = DatabaseTransactionFailure.classify(error) {
                throw DatabaseTransactionRetryExhausted(sqlState: failure.rawValue)
            }
            throw DatabaseTransactionFailure.conflict(error) ?? DatabaseTransactionFailure.unstorableText(error)
                ?? error
        }
    }
}

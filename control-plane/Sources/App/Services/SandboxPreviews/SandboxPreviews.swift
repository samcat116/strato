import Foundation
import NIOCore
import NIOHTTP1
import StratoShared
import Vapor

/// Shows what listens on ports inside sandboxes to a browser (STR-318).
///
/// Previews have their own listener, which never serves Strato's API, because
/// what runs in a sandbox must not share Strato's browser origin. A visitor
/// gets there with a ticket from `POST /api/sandboxes/:id/ports/:port/preview`,
/// which becomes a cookie. Every request needs the permission that exec needs.
/// There are no previews without sign-in.
final class SandboxPreviews: Sendable {
    /// Paths under this belong to the listener and not to the sandbox.
    static let reservedPath = "/.strato/"

    let address: SandboxPreviewAddress
    /// Where people use Strato itself.
    let stratoOrigin: String
    private let signer: SandboxPreviewSigner
    let access: SandboxPreviewAccess
    private let slots = SandboxPreviewSlots()
    private let app: Application

    init(
        address: SandboxPreviewAddress, stratoOrigin: String, signer: SandboxPreviewSigner,
        access: SandboxPreviewAccess, app: Application
    ) {
        self.address = address
        self.stratoOrigin = stratoOrigin.hasSuffix("/") ? String(stratoOrigin.dropLast()) : stratoOrigin
        self.signer = signer
        self.access = access
        self.app = app
    }

    private var cookieName: String { SandboxPreviewRewriting.cookieName(isSecure: address.isSecure) }

    // MARK: - Opening

    /// The address that opens a preview in a browser at `path`. It works once,
    /// within a minute.
    func url(opening pass: SandboxPreviewPass, path: String) throws -> String {
        let ticket = try signer.sign(pass.issued(as: .ticket, path: path))
        return "\(address.origin(of: pass.target))\(Self.reservedPath)open?ticket=\(ticket)"
    }

    /// What programs send in the `X-Strato-Preview-Token` header.
    func token(for pass: SandboxPreviewPass) throws -> (token: String, expiresAt: Date) {
        let pass = pass.issued(as: .access)
        return (try signer.sign(pass), pass.expiresAt)
    }

    // MARK: - Answering

    enum Answer {
        case reply(HTTPMessageHead.WithBody)
        case forward(SandboxPreviewRewriting, allowedBy: SandboxPreviewPass)
    }

    /// Decides what to do with a request from its head alone.
    func answer(_ head: HTTPMessageHead) async -> Answer {
        func page(_ page: SandboxPreviewPage) -> Answer { .reply(page.response(to: head)) }

        guard let (method, path) = head.request, head.headers["host"].count == 1 else {
            return page(.badRequest)
        }
        guard let host = address.resolve(host: head.headers["host"][0]) else {
            return page(
                .init(
                    status: .misdirectedRequest, title: "Not a preview address",
                    message: "Open a port from a sandbox's page in Strato.", link: stratoLink))
        }
        if path.hasPrefix(Self.reservedPath) { return await open(path, host: host, head: head) }

        let headerToken = head.headers.first(name: SandboxPreviewRewriting.tokenHeader)
        guard let pass = pass(in: head, headerToken: headerToken, host: host) else {
            return signIn(head, host: host, returningTo: path)
        }
        let origin = address.origin(of: pass.target)
        // Other previews are on the same site, so their pages can send requests
        // that carry this preview's cookie.
        if headerToken == nil, !["GET", "HEAD", "OPTIONS"].contains(method) || head.isUpgradeRequest,
            head.headers["origin"].contains(where: { $0.lowercased() != origin })
        {
            return page(
                .init(
                    status: .forbidden, title: "Request refused",
                    message: "Pages at other addresses may not send this kind of request to a preview."))
        }
        do {
            guard try await access.allows(pass) else {
                return page(
                    .init(
                        status: .forbidden, title: "No access to this sandbox",
                        message: "Opening a sandbox's ports needs the permission to run commands in it.",
                        link: stratoLink))
            }
        } catch {
            app.logger.error("Could not check access to a preview: \(String(reflecting: error))")
            return page(
                .init(
                    status: .serviceUnavailable, title: "Try again in a moment",
                    message: "Strato could not check your access to this sandbox.", refresh: 5))
        }
        return .forward(SandboxPreviewRewriting(target: pass.target, origin: origin), allowedBy: pass)
    }

    private var stratoLink: (title: String, url: String) { ("Open Strato", stratoOrigin) }

    private func pass(
        in head: HTTPMessageHead, headerToken: String?, host: SandboxPreviewAddress.Host
    ) -> SandboxPreviewPass? {
        let tokens =
            headerToken.map { [$0] }
            ?? SandboxPreviewRewriting.cookies(in: head.headers).filter { $0.name == cookieName }.map(\.value)
        return tokens.lazy.compactMap { self.signer.verify($0, as: .access) }.first { Self.matches($0, host) }
    }

    private static func matches(_ pass: SandboxPreviewPass, _ host: SandboxPreviewAddress.Host) -> Bool {
        switch host {
        case .preview(let target): pass.target == target
        case .shared: true
        }
    }

    /// Exchanges a ticket for a cookie.
    private func open(_ path: String, host: SandboxPreviewAddress.Host, head: HTTPMessageHead) async -> Answer {
        let prefix = Self.reservedPath + "open?ticket="
        guard path.hasPrefix(prefix), head.request?.method == "GET" else {
            return .reply(
                SandboxPreviewPage(
                    status: .notFound, title: "Not found",
                    message: "Addresses under \(Self.reservedPath) are Strato's own."
                ).response(to: head))
        }
        let signedTicket = String(path.dropFirst(prefix.count))
        // Addresses end up in the logs of proxies, so a ticket works only once.
        guard let ticket = signer.verify(signedTicket, as: .ticket),
            Self.matches(ticket, host), let destination = ticket.path,
            let (token, expiresAt) = try? token(for: ticket),
            await app.coordination.claimPreviewTicket(
                signedTicket, ttlSeconds: Int(SandboxPreviewPass.ticketLifetime) + 1)
        else { return signIn(head, host: host, returningTo: "/") }

        var headers: HTTPHeaders = [
            "Set-Cookie": "\(cookieName)=\(token); Path=/; HttpOnly; SameSite=Lax; "
                + "Max-Age=\(Int(expiresAt.timeIntervalSinceNow))" + (address.isSecure ? "; Secure" : "")
        ]
        if address.isShared, pass(in: head, headerToken: nil, host: host)?.target != ticket.target {
            // What the last preview left behind is not this one's business.
            headers.add(name: "Clear-Site-Data", value: "\"cache\", \"storage\"")
        }
        return .reply(HTTPMessageHead.redirect(.seeOther, to: destination, adding: headers))
    }

    /// Sends a person to Strato, which signs them in and sends them back.
    private func signIn(
        _ head: HTTPMessageHead, host: SandboxPreviewAddress.Host, returningTo path: String
    ) -> Answer {
        let isPageLoad =
            head.request?.method == "GET" && !head.isUpgradeRequest
            && (head.headers.first(name: "sec-fetch-mode").map { $0 == "navigate" }
                ?? head.headers["accept"].contains { $0.contains("text/html") })
        guard isPageLoad, case .preview(let target) = host else {
            return .reply(
                SandboxPreviewPage(
                    status: .unauthorized, title: "Open this preview from Strato",
                    message: "Choose Open Port on the sandbox's page.", link: stratoLink
                ).response(to: head))
        }
        let returnPath = path.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return .reply(
            HTTPMessageHead.redirect(
                .found,
                to: "\(stratoOrigin)/sandboxes/open?sandbox=\(target.sandboxID.uuidString.lowercased())"
                    + "&port=\(target.port)&path=\(returnPath)"))
    }

    // MARK: - Reaching the sandbox

    /// Runs `body` with a connection to the port.
    func withStream(to target: SandboxPreviewTarget, _ body: (SandboxStream) async -> Void) async throws {
        guard await slots.take(target.sandboxID) else {
            throw SandboxStreamError(.unavailable, "Too many requests to this sandbox are waiting for an answer.")
        }
        do {
            let stream = try await app.sandboxStreams.open(sandboxID: target.sandboxID, target: .port(target.port))
            await body(stream)
            await stream.close()
        } catch {
            await slots.release(target.sandboxID)
            throw error
        }
        await slots.release(target.sandboxID)
    }

    /// What to tell a visitor when the port could not be reached.
    func page(for error: any Error, target: SandboxPreviewTarget) -> SandboxPreviewPage {
        let sandbox = (
            title: "Open the sandbox in Strato",
            url: "\(stratoOrigin)/sandboxes/\(target.sandboxID.uuidString.lowercased())"
        )
        guard let error = error as? SandboxStreamError else {
            app.logger.error("Could not open a preview: \(String(reflecting: error))")
            return .init(
                status: .badGateway, title: "The preview failed", message: "Strato could not reach the sandbox.",
                link: sandbox)
        }
        let message = error.errorDescription ?? ""
        return switch error.reason {
        case .refused:
            .init(
                status: .badGateway, title: "Nothing is listening on port \(target.port) yet",
                message: "This page loads again by itself. Start a server in the sandbox if there is none.",
                refresh: 3)
        case .unavailable:
            .init(status: .serviceUnavailable, title: "The sandbox can't be reached", message: message, link: sandbox)
        case .unsupported:
            .init(status: .notImplemented, title: "This sandbox has no previews", message: message, link: sandbox)
        default: .init(status: .badGateway, title: "The connection failed", message: message, link: sandbox)
        }
    }

    func close() async { await slots.close() }
}

extension SandboxPreviewPage {
    static let badRequest = SandboxPreviewPage(
        status: .badRequest, title: "Bad request", message: "This is not a request that a preview can answer.")
    static let notHTTP = SandboxPreviewPage(
        status: .badGateway, title: "The server gave no usable answer",
        message: "What listens on this port closed the connection, or does not speak HTTP.")
}

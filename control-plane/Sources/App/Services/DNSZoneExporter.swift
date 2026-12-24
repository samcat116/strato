import AsyncHTTPClient
import Foundation
import NIOCore
import ServiceLifecycle
import StratoShared
import Vapor

/// The exporter's half of STR-427: keeps a directory of zone files the same as
/// what the control plane's `/dns-export/zones` answers.
///
/// It holds one request open at a time and has no other source of change, so an
/// idle deployment costs one request per hold window. When the control plane
/// cannot be reached the files stay as they are, and CoreDNS keeps serving them.
struct DNSZoneExporter: Service {
    /// The least time between the starts of two requests.
    static let minimumInterval: Duration = .seconds(1)
    static let maximumBackoff: Duration = .seconds(30)
    /// Longer than the control plane ever parks a request.
    private static let requestTimeout: TimeAmount = .seconds(60)

    let client: any Client
    let controlPlaneURL: String
    let token: String
    let directory: DNSZoneFileDirectory
    let logger: Logger

    /// Export until the process is asked to stop.
    func run() async throws {
        await cancelWhenGracefulShutdown {
            var etag: String?
            while let current = await self.exportUntilSuccessful(ifChangedFrom: etag) {
                etag = current
            }
        }
    }

    /// Fill the directory once, for an init container.
    ///
    /// Waits for the control plane when there is nothing to serve yet. With
    /// files from an earlier run it makes one attempt and settles for those, so
    /// a control plane outage does not stop DNS from starting.
    func runOnce() async throws {
        guard try directory.isEmpty else {
            do {
                _ = try await export(ifChangedFrom: nil)
            } catch {
                logger.warning("Keeping the zone files already present: \(error)")
            }
            return
        }
        guard await exportUntilSuccessful(ifChangedFrom: nil) != nil else { throw CancellationError() }
    }

    /// Retries until a request succeeds, and returns its ETag. Nil when
    /// cancelled.
    private func exportUntilSuccessful(ifChangedFrom etag: String?) async -> String? {
        let clock = ContinuousClock()
        var backoff = Self.minimumInterval
        while !Task.isCancelled {
            let started = clock.now
            do {
                let current = try await export(ifChangedFrom: etag)
                try await Task.sleep(until: started + Self.minimumInterval, clock: clock)
                return current
            } catch is CancellationError {
                return nil
            } catch {
                logger.warning(
                    "DNS zone export failed; keeping the current files",
                    metadata: ["error": .string("\(error)"), "retryIn": .string("\(backoff)")])
                try? await Task.sleep(for: backoff * Double.random(in: 0.8...1.2), clock: clock)
                backoff = min(backoff * 2, Self.maximumBackoff)
            }
        }
        return nil
    }

    /// One request, and the file changes it calls for.
    ///
    /// A zone whose serial is below the one in its file, or the same with other
    /// contents, means the control plane's database was restored from a backup.
    /// DNS servers ignore a serial that did not rise, so the zones are requested
    /// again with higher ones. Whatever the second answer
    /// holds is written: restored zones matter more than the notice of them.
    func export(ifChangedFrom etag: String?) async throws -> String {
        var answer = try await fetch(ifChangedFrom: etag)
        if let served = directory.highestSerialNotSurpassed(by: answer.zones ?? []) {
            logger.notice(
                "The control plane's DNS serials went back; requesting higher ones",
                metadata: ["servedSerial": .stringConvertible(served)])
            answer = try await fetch(serialsAbove: served)
        }
        let changed = try answer.zones.map(directory.replace(with:)) ?? []
        Telemetry.recordDNSExportSuccess()
        if !changed.isEmpty {
            logger.info("Updated DNS zone files", metadata: ["files": .array(changed.map { .string($0) })])
        }
        return answer.etag
    }

    /// `zones` is nil when they are still those of `etag`.
    private func fetch(
        ifChangedFrom etag: String? = nil, serialsAbove: UInt32? = nil
    ) async throws -> (etag: String, zones: [DNSZoneExport.Zone]?) {
        let query = serialsAbove.map { "?serialsAbove=\($0)" } ?? ""
        let url = URI(string: controlPlaneURL + DNSZoneExportController.path + query)
        let response = try await client.get(url) { request in
            request.timeout = Self.requestTimeout
            request.headers.bearerAuthorization = .init(token: token)
            if let etag { request.headers.replaceOrAdd(name: .ifNoneMatch, value: etag) }
        }
        if response.status == .notModified, let etag { return (etag, nil) }
        guard response.status == .ok, let current = response.headers.first(name: .eTag) else {
            throw ExportError.unexpectedStatus(response.status)
        }
        return (current, try response.content.decode(DNSZoneExport.self).zones)
    }

    enum ExportError: Error, CustomStringConvertible {
        case unexpectedStatus(HTTPResponseStatus)
        case invalidZoneName(String)

        var description: String {
            switch self {
            case .unexpectedStatus(.unauthorized):
                "The control plane refused the token: DNS_EXPORT_TOKEN must be the same on both"
            case .unexpectedStatus(.notFound):
                "The control plane has no DNS export: set DNS_EXPORT_TOKEN on it"
            case .unexpectedStatus(let status):
                "The control plane answered \(status.code) \(status.reasonPhrase)"
            case .invalidZoneName(let name):
                "The control plane sent an invalid zone name: '\(name)'"
            }
        }
    }
}

/// The directory CoreDNS's `auto` plugin watches: one `<zone>.zone` per zone.
struct DNSZoneFileDirectory: Sendable {
    static let suffix = ".zone"
    private static let temporarySuffix = suffix + ".new"

    /// A DNS name has up to 253 characters and a file name up to 255 bytes, so
    /// the last few lengths leave no room for the suffix. Zones this long can't be
    /// turned on: one that cannot be written would hold up every other zone.
    static let longestZoneName = 255 - temporarySuffix.utf8.count

    let url: URL

    var isEmpty: Bool {
        get throws { try fileNames().isEmpty }
    }

    /// Make the directory hold exactly `zones`, and return the files that were
    /// written or removed. Files that do not end in `.zone` are left alone.
    func replace(with zones: [DNSZoneExport.Zone]) throws -> [String] {
        for zone in zones where !DNSNameSyntax.isValidDomainName(zone.name) {
            throw DNSZoneExporter.ExportError.invalidZoneName(zone.name)
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)

        // Removals first: a full disk must not keep a zone published that was
        // turned off.
        var changed: [String] = []
        for name in try fileNames().subtracting(zones.map { $0.name + Self.suffix }).sorted() {
            try FileManager.default.removeItem(at: url.appending(path: name))
            changed.append(name)
        }
        for zone in zones {
            let name = zone.name + Self.suffix
            let contents = Data(zone.contents.utf8)
            guard (try? Data(contentsOf: url.appending(path: name))) != contents else { continue }
            try write(contents, to: zone.name)
            changed.append(name)
        }
        return changed
    }

    /// The highest serial among the files that DNS servers would keep over their
    /// zone in `zones`: the file's serial is higher, or the same for other
    /// contents. Nil when there is none.
    func highestSerialNotSurpassed(by zones: [DNSZoneExport.Zone]) -> UInt32? {
        zones.compactMap { zone in
            guard DNSNameSyntax.isValidDomainName(zone.name),
                let contents = try? String(
                    contentsOf: url.appending(path: zone.name + Self.suffix), encoding: .utf8),
                let served = Self.serial(in: contents)
            else { return nil }
            return served > zone.serial || (served == zone.serial && contents != zone.contents) ? served : nil
        }.max()
    }

    /// Reads what `DNSZoneFileRenderer` writes: `SOA <mname> <rname> (<serial> `.
    private static func serial(in contents: String) -> UInt32? {
        guard let start = contents.firstRange(of: "\tSOA\t")?.upperBound,
            let parenthesis = contents[start...].firstIndex(of: "(")
        else { return nil }
        return UInt32(contents[contents.index(after: parenthesis)...].prefix(while: \.isNumber))
    }

    private func fileNames() throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return Set(try FileManager.default.contentsOfDirectory(atPath: url.path).filter { $0.hasSuffix(Self.suffix) })
    }

    /// CoreDNS may read at any moment, so a file appears whole or not at all.
    /// The temporary name does not end in `.zone`, and the file is readable by
    /// CoreDNS, which runs as another user, before it is renamed into place.
    private func write(_ contents: Data, to zone: String) throws {
        let temporary = url.appending(path: zone + Self.temporarySuffix).path
        guard
            FileManager.default.createFile(
                atPath: temporary, contents: contents, attributes: [.posixPermissions: 0o644])
        else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary]) }
        guard rename(temporary, url.appending(path: zone + Self.suffix).path) == 0 else {
            throw IOError(errnoCode: errno, reason: "rename \(temporary)")
        }
    }
}

import Foundation
import Logging
import StratoShared

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if canImport(Glibc)
import Glibc
#endif

// MARK: - Install mode

/// How this agent process is installed on the host. In container mode, host
/// dependency supervisors are outside the agent's namespace and the agent may
/// not replace its own binary.
public enum AgentInstallMode: Sendable, Equatable {
    /// A bare binary under a process supervisor (systemd, launchd, a shell):
    /// self-update may swap the executable and exit for the supervisor to
    /// restart it.
    case supervisedBinary
    /// Inside a container; `marker` names the evidence. The binary is part of
    /// an immutable image layer — updates ship as a new image — so self-update
    /// refuses.
    case container(marker: String)

    var isContainer: Bool {
        if case .container = self { return true }
        return false
    }

    /// Detects the install mode. The explicit `STRATO_INSTALL_MODE` variable
    /// (baked into the agent's container image) wins in both directions;
    /// otherwise standard container fingerprints are checked, because agents
    /// deployed from images built before the marker existed must still refuse.
    public static func detect(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        initCGroup: () -> String? = { try? String(contentsOfFile: "/proc/1/cgroup", encoding: .utf8) }
    ) -> AgentInstallMode {
        if let explicit = environment["STRATO_INSTALL_MODE"] {
            return explicit == "container"
                ? .container(marker: "STRATO_INSTALL_MODE") : .supervisedBinary
        }
        if fileExists("/.dockerenv") {
            return .container(marker: "/.dockerenv")
        }
        if fileExists("/run/.containerenv") {
            return .container(marker: "/run/.containerenv")
        }
        if let cgroup = initCGroup(),
            cgroup.contains("docker") || cgroup.contains("containerd") || cgroup.contains("kubepods")
        {
            return .container(marker: "/proc/1/cgroup")
        }
        return .supervisedBinary
    }
}

// MARK: - Errors

public enum AgentUpdateError: Error, CustomStringConvertible, Equatable {
    /// The agent runs in a container; its binary is managed externally.
    case managedExternally(marker: String)
    case unresolvableBinaryPath
    case binaryDirectoryNotWritable(String)
    case invalidArtifactURL(String)
    case downloadFailed(String)
    case checksumMismatch(expected: String, actual: String)
    case extractionFailed(String)
    case probeFailed(String)
    /// The new version would work less well on this host than this one does.
    case hostNotReady([HostRequirementReport.Problem])
    /// The new version couldn't change this host as it needs it.
    case hostSetupFailed(String)
    case swapFailed(String)

    public var description: String {
        switch self {
        case .managedExternally(let marker):
            return
                "this agent runs in a container (detected via \(marker)); its binary is managed externally — update the image instead"
        case .unresolvableBinaryPath:
            return "could not resolve the running agent binary's path"
        case .binaryDirectoryNotWritable(let dir):
            return "binary directory \(dir) is not writable by the agent process"
        case .invalidArtifactURL(let url):
            return "invalid artifact URL: \(url)"
        case .downloadFailed(let detail):
            return "artifact download failed: \(detail)"
        case .checksumMismatch(let expected, let actual):
            return "artifact checksum mismatch: expected sha256 \(expected), got \(actual)"
        case .extractionFailed(let detail):
            return "artifact extraction failed: \(detail)"
        case .probeFailed(let detail):
            return "staged binary failed its execution probe: \(detail)"
        case .hostNotReady(let problems):
            return "this host isn't ready for the new version, so the current one stays: "
                + problems.map(\.message).joined(separator: "; ")
        case .hostSetupFailed(let detail):
            return "the new version couldn't set this host up, so the current one stays: \(detail)"
        case .swapFailed(let detail):
            return "binary swap failed: \(detail)"
        }
    }
}

// MARK: - Updater

/// The result of a successful update: the new binary is live at `binaryPath`
/// and the replaced one is preserved at `previousBinaryPath` for manual
/// rollback of a crash-looping update.
public struct AgentUpdateOutcome: Sendable {
    public let binaryPath: String
    public let previousBinaryPath: String
}

/// Replaces the running agent's binary with a downloaded artifact (issue #432).
///
/// The sequence mirrors the staging + atomic-publish pattern of
/// `materializeDisk`: all work happens in a
/// hidden workspace inside the binary's own directory (same filesystem, so the
/// final `rename(2)` is atomic), the artifact's SHA-256 is verified before
/// anything is touched, the staged binary must prove it executes, and the old
/// binary survives as `<binary>.prev`. Any failure before the final rename
/// leaves the running binary untouched.
///
/// The updater deliberately does NOT restart anything: the caller replies to
/// the control plane, shuts the agent down cleanly, and exits with
/// `AgentUpdater.restartExitCode` for the supervisor to start the new binary.
public struct AgentUpdater: Sendable {
    /// Downloads `url` into the file at the given destination path.
    public typealias Downloader = @Sendable (URL, _ destination: String) async throws -> Void
    /// Proves a staged binary executes (default: run it with `--version` and
    /// require exit 0). Throwing fails the update with the old binary intact.
    public typealias BinaryProbe = @Sendable (_ stagedBinary: String) async throws -> Void

    /// Exit code the agent process ends with after a successful swap, chosen
    /// non-zero so a systemd unit with `Restart=on-failure` (what
    /// `deploy/agent/install.sh` writes) restarts it into the new binary.
    /// 75 is EX_TEMPFAIL: "temporary failure, retry" — the closest sysexits
    /// semantic to "start me again".
    public static let restartExitCode: Int32 = 75

    private let logger: Logger
    private let installMode: AgentInstallMode
    private let binaryPathOverride: String?
    private let download: Downloader
    private let probe: BinaryProbe?
    private let runSubprocess: SubprocessRunner
    private let hostCheck: AgentUpdateHostCheck?
    private let rollback: AgentUpdateRollback?
    private let willSetUpHost: (@Sendable () async -> Bool)?
    /// Replaced by tests that check what reaches the disk before the swap.
    var durableFiles = DurableFileWriter()
    /// Replaced by tests, which can run as root.
    var isWritableDirectory: @Sendable (String) -> Bool = { FileManager.default.isWritableFile(atPath: $0) }
    /// Replaced by tests.
    var canChangeThisHost = HostSetupInstaller.canChangeThisHost
    /// Replaced by tests.
    var hostCheckRetryDelay: Duration = .seconds(5)

    /// - Parameter willSetUpHost: Called before the new version makes the changes
    ///   to this host that nobody notices (#2134), and says whether it still may.
    ///   Nil when it may not.
    public init(
        logger: Logger,
        installMode: AgentInstallMode = .detect(),
        binaryPath: String? = nil,
        download: Downloader? = nil,
        probe: BinaryProbe? = nil,
        runSubprocess: SubprocessRunner? = nil,
        hostCheck: AgentUpdateHostCheck? = nil,
        rollback: AgentUpdateRollback? = nil,
        willSetUpHost: (@Sendable () async -> Bool)? = nil
    ) {
        self.logger = logger
        self.installMode = installMode
        self.binaryPathOverride = binaryPath
        self.download = download ?? AgentUpdater.defaultDownload
        self.probe = probe
        self.hostCheck = hostCheck
        self.rollback = rollback
        self.willSetUpHost = willSetUpHost
        // Apple Swift 6.4 can crash when async callbacks are emitted as default
        // arguments across modules. Construct them here; the default-download
        // and default-probe tests exercise these real callback paths.
        self.runSubprocess = runSubprocess ?? SubprocessBudget.run
    }

    /// Downloads, verifies, and atomically installs a new agent binary.
    /// On return the file at the running binary's path is the new build; the
    /// caller still needs to exit and be restarted for it to take effect.
    public func applyUpdate(
        artifactURL: String,
        sha256: String,
        artifactKind: AgentUpdateArtifactKind,
        tarballMember: String?
    ) async throws -> AgentUpdateOutcome {
        try await withStagedBinary(
            artifactURL: artifactURL, sha256: sha256, artifactKind: artifactKind, tarballMember: tarballMember
        ) { stagedBinary in
            var contract = AgentUpdateContract.none
            if hostCheck != nil || rollback != nil || willSetUpHost != nil {
                contract = try await self.contract(of: stagedBinary)
            }
            // Before the check, which can be about something that this installs.
            if let willSetUpHost, contract.setsUpHost, await willSetUpHost() {
                try await setUpHost(with: stagedBinary)
            }
            if let hostCheck {
                if contract.checksHost {
                    let problems = try await newProblems(hostCheck, with: stagedBinary)
                    guard problems.isEmpty else { throw AgentUpdateError.hostNotReady(problems) }
                } else {
                    logger.notice("The new version is too old to check this host before it takes over")
                }
            }
            return contract
        } finish: { contract, stagedBinary, binaryPath in
            try await install(stagedBinary, sha256: sha256, at: binaryPath, contract: contract)
        }
    }

    /// What an update would change on this host and what would stop it (#2136),
    /// in the words of the new version. Installs and changes nothing.
    public func preview(
        artifactURL: String,
        sha256: String,
        artifactKind: AgentUpdateArtifactKind,
        tarballMember: String?
    ) async throws -> (hostSetup: HostSetupReport?, obstacles: [AgentUpdateObstacle]) {
        try await withStagedBinary(
            artifactURL: artifactURL, sha256: sha256, artifactKind: artifactKind, tarballMember: tarballMember,
            installs: false
        ) { stagedBinary in
            let contract = try await self.contract(of: stagedBinary)
            let hostSetup = contract.setsUpHost ? try await planHostSetup(with: stagedBinary) : nil
            var obstacles: [AgentUpdateObstacle] = []
            // An update passes over some hosts that it can't plan for, and fails on others.
            if hostSetup?.optionalProblem != nil, canChangeThisHost,
                let error = try await hostSetupResult(of: stagedBinary, ["--automatic", "--dry-run"]).error
            {
                obstacles.append(
                    AgentUpdateObstacle(summary: "Strato can't set this host up: \(error)", stopsHostSetup: true))
            }
            guard let hostCheck, contract.checksHost else { return (hostSetup, obstacles) }
            obstacles += try await newProblems(hostCheck, with: stagedBinary).map { problem in
                AgentUpdateObstacle(
                    summary: problem.message,
                    changeId: hostSetup?.changes.first { $0.clears.contains(problem.id) }?.id)
            }
            return (hostSetup, obstacles)
        } finish: { result, _, _ in
            result
        }
    }

    /// Downloads and verifies a build, has it used, and removes it again.
    ///
    /// - Parameters:
    ///   - installs: Whether the build has to be able to replace the running one.
    ///   - ask: Runs the new build. Its files stay if that has to be broken off,
    ///     because something may still use them.
    ///   - finish: Gets the answer, the path of the new build and that of the
    ///     running one. Must not run the new build.
    private func withStagedBinary<Answer, Result>(
        artifactURL: String,
        sha256: String,
        artifactKind: AgentUpdateArtifactKind,
        tarballMember: String?,
        installs: Bool = true,
        ask: (_ stagedBinary: String) async throws -> Answer,
        finish: (_ answer: Answer, _ stagedBinary: String, _ binaryPath: String) async throws -> Result
    ) async throws -> Result {
        if case .container(let marker) = installMode {
            throw AgentUpdateError.managedExternally(marker: marker)
        }
        // https (the wire contract) or file:// for air-gapped installs only.
        // Plaintext http is rejected: the integrity checksum is delivered over
        // the same fetch, so a network MITM that can rewrite an http response
        // could supply a matching malicious (binary, sha256) pair and defeat it.
        guard let url = URL(string: artifactURL), let scheme = url.scheme,
            ["https", "file"].contains(scheme.lowercased())
        else {
            // Redacted: the error travels into logs on both sides, and the
            // URL's query string may be a presigned credential.
            throw AgentUpdateError.invalidArtifactURL(DesiredAgentUpdate.redactURL(artifactURL))
        }

        let binaryPath = try resolveBinaryPath()
        var directory = (binaryPath as NSString).deletingLastPathComponent
        if !isWritableDirectory(directory) {
            // Fail before downloading anything if the swap could never succeed.
            guard !installs else { throw AgentUpdateError.binaryDirectoryNotWritable(directory) }
            // An agent that doesn't run as root. It can still ask the new version.
            directory = FileManager.default.temporaryDirectory.path
        }

        // All staging lives in a hidden workspace next to the binary: same
        // filesystem as the final path (the rename below stays atomic) and one
        // directory to clean up on any exit path.
        let workspace = directory + "/.strato-agent-update-" + UUID().uuidString
        try FileManager.default.createDirectory(
            atPath: workspace, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var retainWorkspace = false
        defer { if !retainWorkspace { try? FileManager.default.removeItem(atPath: workspace) } }

        logger.info(
            "Downloading agent update artifact",
            metadata: [
                "url": .string(DesiredAgentUpdate.redactURL(artifactURL)),
                "kind": .string(artifactKind.protocolValue),
            ])
        let artifactPath = workspace + "/artifact"
        try await download(url, artifactPath)

        let actualDigest = try Self.sha256Hex(ofFileAt: artifactPath)
        let expectedDigest = sha256.lowercased()
        guard actualDigest == expectedDigest else {
            throw AgentUpdateError.checksumMismatch(expected: expectedDigest, actual: actualDigest)
        }

        let stagedBinary: String
        switch artifactKind {
        case .unspecified, .UNRECOGNIZED:
            throw AgentUpdateError.extractionFailed("Unsupported artifact kind")
        case .binary:
            stagedBinary = artifactPath
        case .tarball:
            let member = tarballMember ?? "strato-agent"
            let result: ProcessResult
            do {
                result = try await runSubprocess(
                    URL(fileURLWithPath: "/usr/bin/tar"),
                    // Root's tar would give the agent to whoever built the release.
                    ["--no-same-owner", "-xzf", artifactPath, "-C", workspace, member],
                    .imageWork(bytes: SubprocessBudget.fileBytes(artifactPath)))
            } catch {
                retainWorkspace = SubprocessBudget.preserveStaging(after: error)
                throw error
            }
            guard result.terminationStatus == 0 else {
                throw AgentUpdateError.extractionFailed(
                    "tar exited \(result.terminationStatus): \(result.combinedOutput)")
            }
            stagedBinary = workspace + "/" + member
            guard FileManager.default.fileExists(atPath: stagedBinary) else {
                throw AgentUpdateError.extractionFailed("tarball did not contain member '\(member)'")
            }
        }

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: stagedBinary)

        // A checksum only proves we got the file the control plane pointed at,
        // not that the file is a working binary for this host — a wrong-arch
        // or truncated artifact would otherwise crash-loop under the
        // supervisor. Require the staged binary to actually execute.
        let answer: Answer
        do {
            if let probe {
                try await probe(stagedBinary)
            } else {
                let result = try await runStaged(stagedBinary, ["--version"])
                guard result.terminationStatus == 0 else {
                    throw AgentUpdateError.probeFailed(
                        "--version exited \(result.terminationStatus): \(result.combinedOutput)")
                }
            }
            answer = try await ask(stagedBinary)
        } catch {
            retainWorkspace = SubprocessBudget.preserveStaging(after: error)
            throw error
        }
        return try await finish(answer, stagedBinary, binaryPath)
    }

    /// Puts the new build in the place of the running one.
    private func install(
        _ stagedBinary: String, sha256: String, at binaryPath: String, contract: AgentUpdateContract
    ) async throws -> AgentUpdateOutcome {
        // The rename below can reach the disk before the bytes it names. A
        // power loss in between would leave an empty binary that no supervisor
        // can start, so flush the new build first.
        do {
            try durableFiles.synchronizeFile(at: stagedBinary)
        } catch {
            throw AgentUpdateError.swapFailed("could not flush the staged binary: \(error)")
        }

        // Preserve the current binary as .prev via a hard link (no window with
        // a missing binary: the old inode stays reachable while the rename
        // atomically replaces the path). Falls back to a copy on filesystems
        // without hard links.
        let previousPath = binaryPath + ".prev"
        try? FileManager.default.removeItem(atPath: previousPath)
        do {
            try FileManager.default.linkItem(atPath: binaryPath, toPath: previousPath)
        } catch {
            do {
                try FileManager.default.copyItem(atPath: binaryPath, toPath: previousPath)
                try durableFiles.synchronizeFile(at: previousPath)
            } catch {
                throw AgentUpdateError.swapFailed("could not preserve current binary: \(error)")
            }
        }

        // From here on something else than the new build has to be able to undo
        // this, so it watches before there is anything to undo (#2132).
        let rollback = contract.recordsProgress ? rollback : nil
        if let rollback {
            do {
                try await rollback.prepare(
                    stagedBinary: stagedBinary, artifactSHA256: sha256, binaryPath: binaryPath,
                    previousPath: previousPath)
            } catch {
                try? FileManager.default.removeItem(atPath: previousPath)
                throw error
            }
        } else {
            logger.notice(
                "Nothing goes back to this version by itself if the new one doesn't work",
                metadata: ["previousBinaryPath": .string(previousPath)])
        }

        // Raw rename(2): atomic replacement of an existing destination on
        // both Linux and macOS.
        let renameResult = stagedBinary.withCString { staged in
            binaryPath.withCString { destination in
                rename(staged, destination)
            }
        }
        guard renameResult == 0 else {
            let detail = String(cString: strerror(errno))
            // The swap never happened; drop the redundant .prev so a retry
            // starts from the pre-attempt state.
            await rollback?.cancel()
            try? FileManager.default.removeItem(atPath: previousPath)
            throw AgentUpdateError.swapFailed("rename to \(binaryPath): \(detail)")
        }

        // The new build is in place either way. Losing this flush to a power cut
        // only brings the old build back, which updates again.
        do {
            try durableFiles.synchronizeRemoval(at: binaryPath)
        } catch {
            logger.warning(
                "Agent binary replaced, but its directory could not be flushed to disk",
                metadata: ["binaryPath": .string(binaryPath), "error": .string("\(error)")])
        }

        logger.notice(
            "Agent binary replaced; previous build preserved",
            metadata: [
                "binaryPath": .string(binaryPath),
                "previousBinaryPath": .string(previousPath),
            ])
        return AgentUpdateOutcome(binaryPath: binaryPath, previousBinaryPath: previousPath)
    }

    // MARK: - Asking the staged binary

    private func runStaged(
        _ binary: String, _ arguments: [String], budget: SubprocessBudget = .updateProbe
    ) async throws -> ProcessResult {
        do {
            var busyRetries = 50
            while true {
                do {
                    return try await runSubprocess(URL(fileURLWithPath: binary), arguments, budget)
                } catch {
                    guard Self.isTextFileBusy(error), busyRetries > 0 else { throw error }
                    // A child that this agent forked while it wrote the file
                    // holds a copy of that descriptor until it executes.
                    busyRetries -= 1
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
        } catch {
            if SubprocessBudget.preserveStaging(after: error) { throw error }
            throw AgentUpdateError.probeFailed("could not execute staged binary: \(error)")
        }
    }

    private static func isTextFileBusy(_ error: any Error) -> Bool {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return error.code == Int(ETXTBSY) }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isTextFileBusy) ?? false
    }

    /// What the staged agent can do for this one.
    private func contract(of binary: String) async throws -> AgentUpdateContract {
        let result = try await runStaged(binary, ["update-contract"])
        // What an agent says about a command that it doesn't have (EX_USAGE).
        if result.terminationStatus == 64 { return .none }
        guard result.terminationStatus == 0,
            let contract = try? JSONDecoder().decode(AgentUpdateContract.self, from: result.standardOutput)
        else {
            throw AgentUpdateError.probeFailed(
                "update-contract exited \(result.terminationStatus): \(result.combinedOutput)")
        }
        return contract
    }

    /// Lets the staged agent make the changes to this host that nobody notices.
    /// They only add to what the running agent uses, so they stay if the update
    /// goes no further.
    private func setUpHost(with binary: String) async throws {
        let output = try await runStaged(binary, ["host", "setup", "--automatic", "--json"], budget: .hostSetup)
        let result = try? JSONDecoder().decode(HostSetupResult.self, from: output.standardOutput)
        guard output.terminationStatus == 0, let result else {
            throw AgentUpdateError.hostSetupFailed(
                result?.error ?? "host setup exited \(output.terminationStatus): \(output.combinedOutput)")
        }
        guard !result.done.isEmpty else { return }
        logger.notice(
            "The new version set this host up",
            metadata: ["changes": .array(result.done.map { .string($0.summary) })])
    }

    /// What the staged agent would change on this host. Changes nothing.
    private func planHostSetup(with binary: String) async throws -> HostSetupReport? {
        let result = try await hostSetupResult(of: binary, ["--dry-run"])
        // Such as a host that Strato's installer didn't set up. The rest of the
        // preview still counts there.
        guard let problem = result.error else { return result.host }
        return HostSetupReport(mode: HostSetupOptions.Mode.managed.rawValue, problem: problem)
    }

    private func hostSetupResult(of binary: String, _ options: [String]) async throws -> HostSetupResult {
        let output = try await runStaged(binary, ["host", "setup"] + options + ["--json"], budget: .hostPlan)
        guard let result = try? JSONDecoder().decode(HostSetupResult.self, from: output.standardOutput) else {
            throw AgentUpdateError.probeFailed(
                "host setup exited \(output.terminationStatus): \(output.combinedOutput)")
        }
        return result
    }

    /// Lets the staged agent compare its own list with this host (#2131).
    ///
    /// - Returns: What it misses and the running agent doesn't.
    private func newProblems(
        _ hostCheck: AgentUpdateHostCheck, with binary: String
    ) async throws -> [HostRequirementReport.Problem] {
        var newProblems: [HostRequirementReport.Problem] = []
        // Twice, so that a service that is just restarting doesn't stop a rollout.
        for attempt in 1...2 {
            if attempt > 1 { try await Task.sleep(for: hostCheckRetryDelay) }
            let result = try await runStaged(binary, ["check-host"] + hostCheck.options, budget: .hostCheck)
            guard result.terminationStatus == 0,
                let report = try? JSONDecoder().decode(HostRequirementReport.self, from: result.standardOutput)
            else {
                throw AgentUpdateError.probeFailed(
                    "check-host exited \(result.terminationStatus): \(result.combinedOutput)")
            }
            if report.problems.isEmpty { return [] }
            newProblems = report.problems(notIn: await hostCheck.currentReport())
            if newProblems.isEmpty { return [] }
        }
        return newProblems
    }

    // MARK: - Helpers

    private func resolveBinaryPath() throws -> String {
        if let binaryPathOverride { return binaryPathOverride }
        #if os(Linux)
        if let resolved = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe") {
            return resolved
        }
        #endif
        if let path = Bundle.main.executablePath { return path }
        throw AgentUpdateError.unresolvableBinaryPath
    }

    /// Streaming SHA-256 so a multi-hundred-MB artifact is never held in memory.
    static func sha256Hex(ofFileAt path: String) throws -> String {
        do {
            return try FileHashing.sha256Hex(ofFileAt: path)
        } catch {
            throw AgentUpdateError.downloadFailed("downloaded artifact missing at \(path)")
        }
    }

    @Sendable
    public static func defaultDownload(from url: URL, to destination: String) async throws {
        // Local file artifacts (air-gapped hosts: the operator copies the
        // artifact onto the node and passes a file:// override). URLSession
        // rejects file URLs on Linux, so copy directly — the checksum is
        // still verified against the copy before anything is swapped.
        if url.isFileURL {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw AgentUpdateError.downloadFailed("no file at \(url.path)")
            }
            do {
                try FileManager.default.copyItem(atPath: url.path, toPath: destination)
            } catch {
                throw AgentUpdateError.downloadFailed("could not copy local artifact: \(error)")
            }
            return
        }

        let temporaryURL: URL
        let response: URLResponse
        do {
            (temporaryURL, response) = try await URLSession.shared.download(from: url)
        } catch {
            throw AgentUpdateError.downloadFailed("\(error)")
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw AgentUpdateError.downloadFailed(
                "HTTP \(http.statusCode) from \(DesiredAgentUpdate.redactURL(url.absoluteString))")
        }
        do {
            try FileManager.default.moveItem(atPath: temporaryURL.path, toPath: destination)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw AgentUpdateError.downloadFailed("could not move download into staging: \(error)")
        }
    }
}

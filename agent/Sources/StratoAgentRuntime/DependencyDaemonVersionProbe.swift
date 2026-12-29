import Foundation
import StratoAgentCore

#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Live daemon version evidence. Appctl talks to the daemon's own socket;
/// supervised Go binaries without a dependable per-instance version endpoint
/// use their running executable image, not the newly installed path.
enum DependencyDaemonVersionProbe {
    enum AppctlDaemon: String, Sendable {
        case ovs = "ovs-vswitchd"
        case ovn = "ovn-controller"

        var candidates: [String] {
            switch self {
            case .ovs: ["/usr/bin/ovs-appctl", "/usr/sbin/ovs-appctl", "/usr/local/bin/ovs-appctl"]
            case .ovn: ["/usr/bin/ovn-appctl", "/usr/sbin/ovn-appctl", "/usr/local/bin/ovn-appctl"]
            }
        }
    }

    static func appctlVersion(
        _ daemon: AppctlDaemon,
        executor: any NodeDependencyCommandExecuting = NodeDependencyCommandExecutor(),
        isExecutable: @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) async -> String? {
        guard let executable = daemon.candidates.first(where: isExecutable),
            let output = await output(
                executable, arguments: ["-t", daemon.rawValue, "version"], executor: executor),
            let first = output.split(whereSeparator: \.isNewline).first,
            first.hasPrefix(daemon.rawValue + " ")
        else { return nil }
        // OVN reports its own version first, then the OVS library's version.
        // Never mistake a library line or a failed command for daemon evidence.
        return DependencyVersionProbe.parse(String(first))
    }

    static func systemdVersion(
        unit: String,
        candidates: [String],
        arguments: [String],
        executor: any NodeDependencyCommandExecuting = NodeDependencyCommandExecutor()
    ) async -> String? {
        // Only the agent/SPIRE/Alloy units already observed by the modules.
        guard ["spire-agent.service", "strato-alloy.service", "alloy.service"].contains(unit),
            let pid = await mainPID(unit: unit, executor: executor),
            let version = await processVersion(
                pid: pid, candidates: candidates, arguments: arguments, executor: executor),
            await mainPID(unit: unit, executor: executor) == pid
        else { return nil }
        return version
    }

    static func mainPID(unit: String, executor: any NodeDependencyCommandExecuting) async -> Int32? {
        guard
            let result = await output(
                "/usr/bin/systemctl",
                arguments: ["show", unit, "--property=MainPID", "--value"], executor: executor),
            let pid = Int32(result.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1
        else { return nil }
        return pid
    }

    static func processVersion(
        pid: Int32,
        candidates: [String],
        arguments: [String],
        executor: any NodeDependencyCommandExecuting = NodeDependencyCommandExecutor()
    ) async -> String? {
        #if os(Linux)
        return await pinnedProcessVersion(pid: pid, candidates: candidates, arguments: arguments, executor: executor)
        #else
        return nil
        #endif
    }

    // Compile the POSIX implementation on macOS too, where the public probe
    // above returns unknown instead of assuming Linux procfs exists.
    private static func pinnedProcessVersion(
        pid: Int32,
        candidates: [String],
        arguments: [String],
        executor: any NodeDependencyCommandExecuting
    ) async -> String? {
        // Use no caller-supplied commands. In particular do not execute
        // /proc/PID/exe after validating it: PID reuse between validation and
        // spawn could otherwise run an unrelated user's executable as root.
        guard pid > 1, arguments == ["--version"] || arguments == ["-version"] else { return nil }
        // Pin the proc directory as well as its executable. An open proc
        // directory refers to the original process, not a replacement that
        // subsequently acquired the same numeric PID.
        let process = open("/proc/\(pid)", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard process >= 0 else { return nil }
        defer { close(process) }
        let processDirectory = "/proc/\(getpid())/fd/\(process)"
        guard sameMountNamespace(processDirectory: processDirectory) else { return nil }
        let fd = openat(process, "exe", O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var image = stat()
        // The agent keeps this descriptor alive until the bounded child exits.
        // The child resolves this path to the very inode we validated, even
        // if an upgrade unlinked the binary or the daemon's PID gets reused.
        let pinnedPath = "/proc/\(getpid())/fd/\(fd)"
        guard fstat(fd, &image) == 0, sameMountNamespace(processDirectory: processDirectory),
            let target = try? FileManager.default.destinationOfSymbolicLink(atPath: pinnedPath),
            let expected = trustedImagePath(
                target: target, candidates: candidates, uid: image.st_uid, mode: image.st_mode,
                directoryIsTrusted: trustedDirectories),
            expected.hasPrefix("/"),
            let result = await output(pinnedPath, arguments: arguments, executor: executor),
            let version = DependencyVersionProbe.parse(result)
        else { return nil }

        // Do not publish that image as the live daemon if it exited or exec'd
        // a different inode during the observation.
        let current = openat(process, "exe", O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard current >= 0 else { return nil }
        defer { close(current) }
        var after = stat()
        guard fstat(current, &after) == 0, sameMountNamespace(processDirectory: processDirectory),
            after.st_dev == image.st_dev, after.st_ino == image.st_ino
        else { return nil }
        return version
    }

    /// A path displayed by procfs must denote the same host filesystem the
    /// allowlist checks. Do not launch an image selected from another mount
    /// namespace (for example, an externally sandboxed service).
    private static func sameMountNamespace(processDirectory: String) -> Bool {
        let files = FileManager.default
        guard let ours = try? files.destinationOfSymbolicLink(atPath: "/proc/self/ns/mnt"),
            let theirs = try? files.destinationOfSymbolicLink(atPath: processDirectory + "/ns/mnt")
        else { return false }
        return ours == theirs
    }

    /// Independent of /proc so negative cases can be asserted on every test
    /// platform. Only a regular executable installed at a root-controlled
    /// path may be invoked; a deleted image is fine because the fd pins it.
    static func trustedImagePath(
        target: String,
        candidates: [String],
        uid: uid_t,
        mode: mode_t,
        directoryIsTrusted: (String) -> Bool
    ) -> String? {
        guard uid == 0,
            mode & mode_t(S_IFMT) == mode_t(S_IFREG),
            mode & 0o6022 == 0, mode & 0o111 != 0
        else { return nil }
        let deletedSuffix = " (deleted)"
        let path = target.hasSuffix(deletedSuffix) ? String(target.dropLast(deletedSuffix.count)) : target
        guard path.hasPrefix("/"),
            candidates.contains(where: {
                $0.hasPrefix("/") && ($0 == path || URL(fileURLWithPath: $0).resolvingSymlinksInPath().path == path)
            }),
            directoryIsTrusted(path)
        else { return nil }
        return path
    }

    private static func trustedDirectories(of executable: String) -> Bool {
        var directory = URL(fileURLWithPath: executable).deletingLastPathComponent()
        while true {
            var info = stat()
            guard lstat(directory.path, &info) == 0, info.st_uid == 0,
                info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), info.st_mode & 0o022 == 0
            else { return false }
            if directory.path == "/" { return true }
            directory.deleteLastPathComponent()
        }
    }

    private static func output(
        _ executable: String,
        arguments: [String],
        executor: any NodeDependencyCommandExecuting
    ) async -> String? {
        guard
            let command = try? BoundedHostCommand(
                executable: executable, arguments: arguments, timeout: .seconds(3),
                outputLimitBytes: 16 * 1024, environment: ["LC_ALL": "C"]),
            let result = try? await executor.execute(command), result.terminationStatus == 0
        else { return nil }
        return result.combinedOutput
    }
}

import Foundation

/// One side of `strato sandbox cp`: a local path, or `<sandbox-id>:/path`.
public enum SandboxCopyEndpoint: Equatable, Sendable {
    case local(String)
    case sandbox(id: String, path: String)

    /// As in `scp`, a colon before the first slash means a remote path.
    public init(_ argument: String) throws {
        guard let colon = argument.firstIndex(of: ":"), !argument[..<colon].contains("/") else {
            guard !argument.isEmpty else { throw CLIError.config("A path to copy must not be empty.") }
            self = .local(argument)
            return
        }
        let id = String(argument[..<colon])
        let path = String(argument[argument.index(after: colon)...])
        guard UUID(uuidString: id) != nil else {
            throw CLIError.config(
                "'\(id)' is not a sandbox id. For a local file with a colon in its name, write './\(argument)'.")
        }
        guard path.hasPrefix("/") else {
            throw CLIError.config("The path in the sandbox must be absolute, as in '\(id):/work/\(path)'.")
        }
        self = .sandbox(id: id, path: path)
    }

    /// Where `source` goes if it is copied to `destination`: into it under its
    /// own name if `destination` ends in a slash, and exactly there otherwise.
    /// A source such as `.` has no name and stands for its contents.
    public static func destination(_ destination: String, for source: String) -> String {
        guard destination.hasSuffix("/") else { return destination }
        let name = source.split(separator: "/").last.map(String.init)
        guard let name, name != ".", name != ".." else { return destination }
        return destination + name
    }
}

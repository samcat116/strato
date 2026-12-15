import Fluent
import Foundation
import Vapor

/// `App reparent-folder` — the operator's repair for a folder whose stored
/// parent chain loops or runs past the supported depth (STR-372, STR-373).
///
/// The HTTP move route cannot do this: authorization assembles the folder's
/// ancestor chain before deciding, and a chain that never reaches the
/// organization is refused for everyone, administrators included. That refusal
/// is the point, so it is not relaxed. This command runs with the trust of the
/// shell the control plane runs in, the same level a hand-written `UPDATE`
/// needed, and it goes through the same validated move: the new parent must be
/// outside the folder's subtree and the result must fit the depth bound.
///
/// The operator names the new parent. Nothing here guesses one: where a folder
/// belongs is not something the corrupt rows can say.
struct ReparentFolderCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "folder", help: "Id of the folder to move")
        var folder: String?

        @Option(name: "parent", help: "Id of the new parent folder (same organization)")
        var parent: String?

        @Flag(name: "root", help: "Move the folder to the top level of its organization instead")
        var root: Bool
    }

    var help: String {
        "Move a folder under an explicit parent (or the organization root), bypassing authorization. "
            + "For repairing folder cycles reported by GET /api/hierarchy/validate."
    }

    struct UsageError: Error, CustomStringConvertible {
        let description: String
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        guard let folderID = signature.folder.flatMap(UUID.init(uuidString:)) else {
            throw UsageError(description: "reparent-folder refused: --folder must be a folder id.")
        }
        let parentID: UUID?
        switch (signature.parent, signature.root) {
        case (let parent?, false):
            guard let id = UUID(uuidString: parent) else {
                throw UsageError(description: "reparent-folder refused: --parent must be a folder id.")
            }
            parentID = id
        case (nil, true):
            parentID = nil
        default:
            throw UsageError(description: "reparent-folder refused: pass exactly one of --parent or --root.")
        }

        let app = context.application
        guard let folder = try await OrganizationalUnit.find(folderID, on: app.db) else {
            throw UsageError(description: "reparent-folder refused: no folder \(folderID).")
        }
        let moved = try await FolderTreeService.move(
            folderID: folderID, organizationID: folder.$organization.id, under: parentID, on: app.db)

        app.logger.notice(
            "Folder reparented by operator command",
            metadata: [
                "folderID": .string(folderID.uuidString),
                "newParentID": .string(parentID?.uuidString ?? "root"),
            ])
        context.console.print("Moved '\(moved.name)' to \(moved.path) (depth \(moved.depth)).")
        context.console.print(
            "Run GET /api/hierarchy/validate; rebuild any remaining stale paths with POST /api/hierarchy/repair.")
    }
}

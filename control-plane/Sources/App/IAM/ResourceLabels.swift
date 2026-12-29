import Vapor

/// A resource that carries labels and annotations (STR-465).
///
/// - **Labels** are for access decisions, so changing one takes
///   `IAMRoleRegistry.labelAction` on top of the resource's own update action.
/// - **Annotations** are free-form notes. Nothing may use one to decide access,
///   which is why the resource's update action is enough to change them.
///
/// Neither is inherited: a project's labels say nothing about the VMs in it.
///
/// To add a type: two columns in a migration, this conformance, `Validate` on
/// its create and update bodies, and `Request.authorizedLabelChange` before the
/// update is saved.
protocol LabeledResource: AnyObject {
    var labels: [String: String] { get set }
    var annotations: [String: String] { get set }
}

extension Organization: LabeledResource {}
extension OrganizationalUnit: LabeledResource {}
extension Project: LabeledResource {}
extension VM: LabeledResource {}

extension Request {
    /// The labels an update has to store, or nil when it changes none.
    ///
    /// Throws `403` when the update changes labels and the caller may not, so
    /// call it before anything is saved: the whole request is refused, never
    /// stored without its labels. Sending back the labels a resource already
    /// has is not a change, so an editor can save a form that contains them.
    ///
    /// Assign only a non-nil result. Writing back labels that looked unchanged
    /// could undo a change somebody else made since `resource` was read, and
    /// nothing was decided for that write.
    func authorizedLabelChange(
        _ requested: [String: String]?, of resource: some LabeledResource, at node: IAMNode
    ) async throws -> [String: String]? {
        guard let requested, requested != resource.labels else { return nil }
        try await requireLabelAction(on: node)
        return requested
    }

    /// The labels a new resource starts with. Setting any takes the label
    /// action on `container`, because the resource doesn't exist yet.
    func authorizedInitialLabels(
        _ requested: [String: String]?, in container: IAMNode
    ) async throws -> [String: String] {
        guard let requested, !requested.isEmpty else { return [:] }
        try await requireLabelAction(on: container)
        return requested
    }

    private func requireLabelAction(on node: IAMNode) async throws {
        guard try await can(IAMRoleRegistry.labelAction, on: node) else {
            throw Abort(
                .forbidden,
                reason: "Changing labels requires '\(IAMRoleRegistry.labelAction)'. Nothing was saved.")
        }
    }
}

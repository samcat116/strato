/// OCI and Docker media types used for registry manifest requests.
public enum OCIMediaType {
    public static let ociManifest = "application/vnd.oci.image.manifest.v1+json"
    public static let ociIndex = "application/vnd.oci.image.index.v1+json"
    public static let dockerManifest = "application/vnd.docker.distribution.manifest.v2+json"
    public static let dockerManifestList = "application/vnd.docker.distribution.manifest.list.v2+json"
    public static let ociConfig = "application/vnd.oci.image.config.v1+json"

    /// The agent and control plane negotiate the same representation in the same order.
    public static let manifestAcceptTypes = [
        ociIndex, ociManifest, dockerManifestList, dockerManifest,
    ]

    public static let manifestAcceptHeader = manifestAcceptTypes.joined(separator: ", ")

    /// True when the media type names a multi-platform index (OCI index or
    /// Docker manifest list) that must be narrowed to one platform manifest.
    public static func isIndex(_ mediaType: String) -> Bool {
        mediaType == ociIndex || mediaType == dockerManifestList
    }

    /// True when the media type names a single-platform image manifest.
    public static func isManifest(_ mediaType: String) -> Bool {
        mediaType == ociManifest || mediaType == dockerManifest
    }
}

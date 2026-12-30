import Fluent
import Vapor

func routes(_ app: Application) throws {
    // Register controllers
    try app.register(collection: HealthController())
    try app.register(collection: IdentityTokenIssuerController())
    try app.register(collection: UserController())
    // Self-service passkey management for the signed-in user
    try app.register(collection: PasskeyController())
    try app.register(collection: VMController())
    try app.register(collection: VMFleetRunController())
    // Sandboxes: OCI-image Firecracker microVMs (issue #413)
    try app.register(collection: SandboxController())
    try app.register(collection: OperationController())
    try app.register(collection: OrganizationController())
    try app.register(collection: AuthorizationController())
    // IAM tier-2 guardrails + policy-set versioning (issue #479)
    try app.register(collection: GuardrailController())
    // IAM role definitions + the action catalog (issue #605)
    try app.register(collection: RoleController())
    // IAM authored Cedar policies (issue #606)
    try app.register(collection: PolicyController())
    // Policies: what is allowed or blocked, for whom, where and until when (#2002)
    try app.register(collection: AccessPolicyController())
    // IAM authorization decision logs (issue #481)
    try app.register(collection: IAMDecisionLogController())
    try app.register(collection: APIKeyController())
    // OAuth device grant + CLI session management (issue #558)
    try app.register(collection: OAuthController())
    try app.register(collection: APIDocumentationController())
    try app.register(collection: AgentWebSocketController())
    try app.register(collection: AgentDesiredStateController())
    try app.register(collection: DNSZoneExportController())
    try app.register(collection: AgentUpdateBridgeController())
    try app.register(collection: AgentSandboxIdleFenceController())
    try app.register(collection: AgentGuestIdentityController())
    try app.register(collection: AgentGuestCertificateController())
    try app.register(collection: AgentVolumeSnapshotExportController())

    // Hierarchical IAM controllers
    // Projects themselves are served by generated handlers — see
    // `registerGeneratedAPIHandlers` below.
    try app.register(collection: OrganizationalUnitController())
    try app.register(collection: OrganizationalUnitMemberController())
    try app.register(collection: ProjectMemberController())
    // Registry pull secrets for private sandbox images (issue #414)
    try app.register(collection: RegistryPullSecretController())
    try app.register(collection: ResourceQuotaController())
    try app.register(collection: HierarchyController())

    // Groups controller
    try app.register(collection: GroupController())
    try app.register(collection: GroupMachineController())

    // OIDC controller
    try app.register(collection: OIDCController())
    // Agent management controller
    try app.register(collection: AgentController())
    // Sites (availability zones) grouping agents into shared OVN deployments
    try app.register(collection: SiteController())
    // Agent-reported physical disks and operator OSD eligibility.
    try app.register(collection: StorageDeviceController())
    // Bring-your-own Ceph cluster registration and project-scoped RBD pools.
    try app.register(collection: CephStorageController())
    try app.register(collection: ObjectStorageGatewayController())
    try app.register(collection: ObjectStorageAccountController())
    try app.register(collection: ObjectStorageBucketController())
    try app.register(collection: ObjectStorageKeyController())
    try app.register(collection: ObjectStorageRoleController())

    // SCIM controllers
    try app.register(collection: SCIMController())
    try app.register(collection: SCIMTokenController())

    // Shared Signals Framework receiver (issue #38)
    try app.register(collection: SSFStreamController())

    // User-managed webhook notifications (issue #559)
    try app.register(collection: WebhookSubscriptionController())

    // Image management controller
    try app.register(collection: ImageController())

    // Volume management controller
    try app.register(collection: VolumeController())

    // Network management controller
    try app.register(collection: NetworkController())
    try app.register(collection: NetworkACLController())

    // Floating IPs: external address pools + VM NIC attachments (issue #344)
    try app.register(collection: FloatingIPController())
    try app.register(collection: LoadBalancerController())
    try app.register(collection: SecurityGroupController())

    // DNS zones, records, and zone↔network attachments (issue #770). Model
    // only — nothing realizes these yet.
    try app.register(collection: DNSController())

    // Console WebSocket controller for VM console streaming
    try app.register(collection: ConsoleWebSocketController())

    // VM graphics console: mint + attach for the VNC relay (issue #566)
    try app.register(collection: VNCWebSocketController())

    // VM and sandbox guest-exec attach WebSockets (STR-81)
    try app.register(collection: GuestExecWebSocketController())

    // Connections to ports inside sandboxes (STR-318)
    try app.register(collection: SandboxPortController())

    // VM Logs controller for querying logs from Loki
    try app.register(collection: LogsController())

    // Whether a newer Strato release exists (#2136)
    try app.register(collection: ReleaseController())

    // Audit trail query API (issue #39)
    try app.register(collection: AuditEventController())
    try app.register(collection: LabelChangeController())
    try app.register(collection: LabelKeyController())
    try app.register(collection: LabelLockController())

    // Workload Identity (SPIFFE / SPIRE) read API
    try app.register(collection: WorkloadIdentityController())
    try app.register(collection: OrganizationWorkloadIdentityController())

    // Workload principals (issue #491): service accounts and the workload
    // registry mapping SPIFFE IDs to principals.
    try app.register(collection: ServiceAccountController())
    try app.register(collection: WorkloadRegistrationController())

    // OpenAPI Vapor transport (spec-first, issue #583): surfaces whose handlers
    // are generated from Sources/App/openapi.yaml. Registered last so a
    // hand-written controller can never shadow a generated route unnoticed —
    // the drift suite asserts each generated route is registered exactly once.
    try registerGeneratedAPIHandlers(on: app)
}

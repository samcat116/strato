import ArgumentParser
import StratoCLICore

@main
struct Strato: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "strato",
        abstract: "Command-line interface for the Strato private cloud platform.",
        version: BuildInfo.displayVersion,
        subcommands: [
            Login.self,
            Logout.self,
            ContextCommand.self,
            APICommand.self,
            VMCommand.self,
            SandboxCommand.self,
            VolumeCommand.self,
            BucketCommand.self,
            ObjectStorageCommand.self,
            ImageCommand.self,
            NetworkCommand.self,
            DNSCommand.self,
            AgentCommand.self,
            ResourceClassCommand.self,
            ProjectCommand.self,
            OrgCommand.self,
            QuotaCommand.self,
            OperationCommand.self,
            LoadBalancerCommand.self,
            FloatingIPCommand.self,
            SecurityGroupCommand.self,
            FolderCommand.self,
            GroupCommand.self,
            SiteCommand.self,
            StorageDeviceCommand.self,
            CephCommand.self,
            ServiceAccountCommand.self,
            PolicyCommand.self,
            IAMCommand.self,
            GuardrailCommand.self,
            RoleCommand.self,
            CustomPolicyCommand.self,
            AuditCommand.self,
            WebhookCommand.self,
        ]
    )
}

extension OutputFormat: ExpressibleByArgument {}

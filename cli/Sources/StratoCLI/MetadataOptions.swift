import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

/// Narrows a list by what the listed resources are labeled with.
struct MetadataFilterOptions: ParsableArguments {
    @Option(
        name: .long,
        help: ArgumentHelp(
            """
            Keep only what matches: label:KEY=VALUE, label:KEY for any value, or '!label:KEY' for what lacks it. \
            Use annotation: the same way. Repeat to combine; all must match.
            """, valueName: "filter"))
    var filter: [String] = []

    var query: [String]? { filter.isEmpty ? nil : filter }
}

/// What a new resource starts with.
struct NewMetadataOptions: ParsableArguments {
    @Option(
        name: .long,
        help: ArgumentHelp(
            "Label, for access decisions. Takes the label permission. Repeat for more.", valueName: "key=value"))
    var label: [String] = []

    @Option(name: .long, help: ArgumentHelp("Free-form annotation. Repeat for more.", valueName: "key=value"))
    var annotation: [String] = []

    func validate() throws {
        _ = try labels
        _ = try annotations
    }

    var labels: Components.Schemas.ResourceLabels? {
        get throws { try parseMetadata(label, flag: "--label").map { .init(additionalProperties: $0) } }
    }

    var annotations: Components.Schemas.ResourceAnnotations? {
        get throws { try parseMetadata(annotation, flag: "--annotation").map { .init(additionalProperties: $0) } }
    }
}

struct MetadataChangeOptions: ParsableArguments {
    @Option(name: .long, help: ArgumentHelp("Add or change a label. Repeat for more.", valueName: "key=value"))
    var label: [String] = []

    @Option(name: .long, help: ArgumentHelp("Remove a label. Repeat for more.", valueName: "key"))
    var removeLabel: [String] = []

    @Option(name: .long, help: ArgumentHelp("Add or change an annotation. Repeat for more.", valueName: "key=value"))
    var annotation: [String] = []

    @Option(name: .long, help: ArgumentHelp("Remove an annotation. Repeat for more.", valueName: "key"))
    var removeAnnotation: [String] = []

    func validate() throws { _ = try changes }

    var changes: MetadataChanges {
        get throws {
            try MetadataChanges(
                labels: label, removedLabels: removeLabel, annotations: annotation,
                removedAnnotations: removeAnnotation)
        }
    }
}

/// The new labels and annotations of a resource. A map that didn't change is
/// nil: the API keeps what it isn't sent, and only a caller who may change
/// labels gets to send different ones.
struct MetadataUpdate {
    let labels: Components.Schemas.ResourceLabels?
    let annotations: Components.Schemas.ResourceAnnotations?

    init(from current: ResourceMetadata, to next: ResourceMetadata) {
        labels = next.labels == current.labels ? nil : .init(additionalProperties: next.labels)
        annotations = next.annotations == current.annotations ? nil : .init(additionalProperties: next.annotations)
    }
}

/// The arguments that name one resource, and how to read and change its labels
/// and annotations.
protocol MetadataTarget: ParsableArguments {
    /// As in "Show or change the labels and annotations of `description`."
    static var description: String { get }
    func read(_ client: any APIProtocol, _ environment: CLIEnvironment) async throws -> ResourceMetadata?
    func write(_ update: MetadataUpdate, _ client: any APIProtocol, _ environment: CLIEnvironment) async throws
}

/// `strato <type> labels`: one command for every kind of resource.
struct LabelsCommand<Target: MetadataTarget>: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(
            commandName: "labels",
            abstract: "Show or change the labels and annotations of \(Target.description).",
            discussion: """
                Without options, shows them. Labels are for access decisions, and changing them takes the label \
                permission. Annotations are free-form notes. Neither is inherited by what is inside.
                """)
    }

    @OptionGroup var global: GlobalOptions
    @OptionGroup var target: Target
    @OptionGroup var options: MetadataChangeOptions

    func run() async throws {
        try await runHandlingCLIErrors {
            let environment = try CLIEnvironment.resolve(global)
            let client = environment.makeClient()
            func read() async throws -> ResourceMetadata {
                guard let metadata = try await target.read(client, environment) else {
                    throw CLIError.unexpectedResponse(
                        "This control plane doesn't support labels on \(Target.description) yet.")
                }
                return metadata
            }

            var metadata = try await read()
            let next = try options.changes.applied(to: metadata)
            if next != metadata {
                try await target.write(MetadataUpdate(from: metadata, to: next), client, environment)
                metadata = try await read()
            }
            try printResult(metadata, format: global.output) {
                var table = TextTable(headers: ["kind", "key", "value"])
                for (kind, values) in [("label", metadata.labels), ("annotation", metadata.annotations)] {
                    for (key, value) in values.sorted(by: { $0.key < $1.key }) { table.addRow([kind, key, value]) }
                }
                return table
            }
        }
    }
}

import Testing

@testable import StratoCLICore

@Suite("Labels and annotations on the command line")
struct ResourceMetadataTests {
    @Test("The first equals sign ends the key, and a value may be empty")
    func parsing() throws {
        #expect(try parseMetadata([], flag: "--label") == nil)
        #expect(
            try parseMetadata(["team=web", "query=a=b", "seen="], flag: "--label")
                == ["team": "web", "query": "a=b", "seen": ""])
    }

    @Test("What isn't a pair, or sets a key twice, is refused", arguments: [["team"], ["=web"], ["a=1", "a=2"]])
    func invalid(entries: [String]) {
        #expect(throws: CLIError.self) { try parseMetadata(entries, flag: "--label") }
    }

    @Test("A change leaves the other keys alone, and can be repeated")
    func applying() throws {
        let changes = try MetadataChanges(
            labels: ["team=db"], removedLabels: ["tier"], annotations: ["note=new"], removedAnnotations: ["owner"])
        let current = ResourceMetadata(
            labels: ["team": "web", "tier": "prod", "data": "secret"], annotations: ["owner": "kim"])
        let next = changes.applied(to: current)
        #expect(next == ResourceMetadata(labels: ["team": "db", "data": "secret"], annotations: ["note": "new"]))
        #expect(changes.applied(to: next) == next)
    }

    @Test("One key can't be set and removed together, but a label and an annotation may share it")
    func contradiction() throws {
        #expect(throws: CLIError.self) {
            try MetadataChanges(labels: ["a=1"], removedLabels: ["a"], annotations: [], removedAnnotations: [])
        }
        _ = try MetadataChanges(labels: ["a=1"], removedLabels: [], annotations: [], removedAnnotations: ["a"])
    }

    @Test("Pairs are shown in the order of their keys")
    func formatting() {
        #expect(formatMetadata(["b": "2", "a": "1"]) == "a=1, b=2")
        #expect(formatMetadata(nil).isEmpty)
    }
}

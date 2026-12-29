import Foundation

#if canImport(FoundationXML)
import FoundationXML
#endif

/// The elements of a small document that hold text, without the root's name.
struct XMLValues {
    private(set) var values: [(path: String, text: String)] = []

    init?(_ document: Data) {
        let reader = Reader()
        let parser = XMLParser(data: document)
        parser.delegate = reader
        // On Linux, `parse` is content with a document that stops halfway.
        guard parser.parse(), reader.isComplete else { return nil }
        values = reader.values
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var isComplete = false
        var values: [(path: String, text: String)] = []
        private var path: [String] = []
        private var text = ""

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
            qualifiedName: String?, attributes: [String: String]
        ) {
            path.append(elementName)
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(
            _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?
        ) {
            let found = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !found.isEmpty { values.append((path.dropFirst().joined(separator: "/"), found)) }
            text = ""
            path.removeLast()
            isComplete = path.isEmpty
        }
    }
}

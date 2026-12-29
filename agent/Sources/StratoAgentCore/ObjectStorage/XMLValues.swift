import Foundation

#if canImport(FoundationXML)
import FoundationXML
#endif

/// The elements of a small document that hold text and no other elements,
/// without the root's name. Spaces count: they can be all of a rule's prefix.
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
        /// Between elements, whitespace is only the document's layout.
        private var holdsElements = false

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
            qualifiedName: String?, attributes: [String: String]
        ) {
            path.append(elementName)
            text = ""
            holdsElements = false
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(
            _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?
        ) {
            if !holdsElements, !text.isEmpty { values.append((path.dropFirst().joined(separator: "/"), text)) }
            text = ""
            holdsElements = true
            path.removeLast()
            isComplete = path.isEmpty
        }
    }
}

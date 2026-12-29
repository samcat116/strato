import Foundation

#if canImport(FoundationXML)
import FoundationXML
#endif

/// A page of the versions of objects in a bucket, or of its unfinished uploads.
struct ObjectListing: Equatable {
    struct Item: Equatable {
        var key = ""
        /// The version's, or the upload's.
        var id = ""
    }

    var items: [Item] = []
    /// What to ask for to get the next page. Nil on the last one.
    var next: [String: String]?

    init?(_ body: Data) {
        let reader = Reader()
        let parser = XMLParser(data: body)
        parser.delegate = reader
        // On Linux, `parse` is content with a document that stops halfway.
        guard parser.parse(), reader.isListing, reader.isComplete else { return nil }
        // Only then are the names encoded. The gateway doesn't do so for uploads.
        let isEncoded = reader.values["EncodingType"] == "url"
        func decoded(_ text: String) -> String? { isEncoded ? text.removingPercentEncoding : text }
        for item in reader.items {
            guard let key = decoded(item.key), !key.isEmpty, !item.id.isEmpty else { return nil }
            items.append(Item(key: key, id: item.id))
        }
        guard reader.values["IsTruncated"] == "true" else { return }
        guard let marker = reader.values["NextKeyMarker"].flatMap(decoded), !marker.isEmpty else { return nil }
        next = ["key-marker": marker]
        next?["version-id-marker"] = reader.values["NextVersionIdMarker"]
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var isListing = false
        var isComplete = false
        var items: [Item] = []
        var values: [String: String] = [:]
        private var path: [String] = []
        private var text = ""

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
            qualifiedName: String?, attributes: [String: String]
        ) {
            if path.isEmpty { isListing = ["ListVersionsResult", "ListMultipartUploadsResult"].contains(elementName) }
            path.append(elementName)
            text = ""
            if path.count == 2, ["Version", "DeleteMarker", "Upload"].contains(elementName) { items.append(Item()) }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(
            _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?
        ) {
            if path.count == 2 {
                values[elementName] = text
            } else if path.count == 3, !items.isEmpty, ["Version", "DeleteMarker", "Upload"].contains(path[1]) {
                switch elementName {
                case "Key": items[items.count - 1].key = text
                case "VersionId", "UploadId": items[items.count - 1].id = text
                default: break
                }
            }
            path.removeLast()
            isComplete = path.isEmpty
        }
    }
}

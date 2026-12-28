import Foundation

/// Minimal fixed-width table renderer for human output.
public struct TextTable: Sendable {
    private let headers: [String]
    private var rows: [[String]] = []

    public init(headers: [String]) {
        self.headers = headers
    }

    public mutating func addRow(_ cells: [String]) {
        rows.append(cells)
    }

    // Most terminals give wide/fullwidth and emoji graphemes two columns.
    // Match once per grapheme so a joined emoji still occupies just two.
    private static let wide = try? NSRegularExpression(pattern: #"[\p{ea=W}\p{ea=F}\p{Emoji_Presentation}\x{FE0F}]"#)

    private static func width(_ text: String) -> Int {
        if text.utf8.allSatisfy({ $0 < 128 }) { return text.utf8.count }
        return text.reduce(0) { width, character in
            guard !character.isASCII, let wide else { return width + 1 }
            let cluster = String(character)
            let match = wide.firstMatch(in: cluster, range: NSRange(cluster.startIndex..., in: cluster))
            return width + (match == nil ? 1 : 2)
        }
    }

    public func render() -> String {
        let titles = headers.map { $0.uppercased() }
        var widths = titles.map(Self.width)
        for row in rows {
            for (index, cell) in row.enumerated() where index < widths.count {
                widths[index] = max(widths[index], Self.width(cell))
            }
        }

        func line(_ cells: [String]) -> String {
            cells.enumerated()
                .map { index, cell in
                    // Padding via NSString uses UTF-16 lengths and can truncate a grapheme.
                    guard index < widths.count else { return cell }
                    return cell + String(repeating: " ", count: widths[index] - Self.width(cell))
                }
                .joined(separator: "  ")
                // Remove trailing spaces on the last column.
                .replacingOccurrences(of: " +$", with: "", options: .regularExpression)
        }

        var output = [line(titles)]
        output.append(contentsOf: rows.map(line))
        return output.joined(separator: "\n")
    }
}

import Foundation

/// One page of the Help (ui.md section 9.12).
public struct HelpTopic: Identifiable, Equatable, Sendable {
    public enum Block: Equatable, Sendable {
        case heading(AttributedString)
        case paragraph(AttributedString)
        /// With a number in a numbered list.
        case item(Int?, AttributedString)
        case shortcut(command: String, keys: [String])

        /// What a search looks through.
        var text: String {
            switch self {
            case .heading(let text), .paragraph(let text), .item(_, let text): String(text.characters)
            case .shortcut(let command, let keys): ([command] + keys).joined(separator: " ")
            }
        }
    }

    /// A page may use only level 1 for its title, level 2 for headings, paragraphs, flat lists, bold, italic and code.
    public enum MarkdownError: Error, Equatable {
        case noTitle
        case unsupported(String)
    }

    /// The topic that Help › Keyboard Shortcuts opens.
    public static let keyboardShortcuts = "keyboard-shortcuts"

    public let id: String
    public let title: String
    public var blocks: [Block]

    public init(id: String, markdown: String) throws {
        let text = try AttributedString(markdown: markdown)
        var title: String?
        var blocks: [Block] = []
        for (intent, range) in text.runs[\.presentationIntent] {
            var part = AttributedString(text[range])
            let plain = String(part.characters)
            let allowed: InlinePresentationIntent = [.emphasized, .stronglyEmphasized, .code, .softBreak]
            guard
                part.runs.allSatisfy({
                    $0.link == nil && $0.imageURL == nil && ($0.inlinePresentationIntent ?? []).isSubset(of: allowed)
                })
            else { throw MarkdownError.unsupported(plain) }
            part.presentationIntent = nil

            // From the inside out.
            let kinds = (intent?.components ?? []).map(\.kind)
            switch (kinds.first, kinds.dropFirst().first, kinds.dropFirst(2).first, kinds.count) {
            case (.header(level: 1), nil, nil, _) where title == nil && blocks.isEmpty: title = plain
            case (.header(level: 2), nil, nil, _): blocks.append(.heading(part))
            case (.paragraph, nil, nil, _): blocks.append(.paragraph(part))
            case (.paragraph, .listItem(let number), .orderedList, 3): blocks.append(.item(number, part))
            case (.paragraph, .listItem, .unorderedList, 3): blocks.append(.item(nil, part))
            default: throw MarkdownError.unsupported(plain)
            }
        }
        guard let title else { throw MarkdownError.noTitle }
        self.id = id
        self.title = title
        self.blocks = blocks
    }

    /// Whether each word of the query is somewhere in the topic, case and diacritics aside.
    func matches(_ query: String) -> Bool {
        let text = ([title] + blocks.map(\.text)).joined(separator: "\n")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedStandardContains($0) }
    }
}

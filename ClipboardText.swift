import AppKit

// Only these representations can produce text. Use the same list for old and new history rows.
enum ClipboardText {
    private static let utf16 = NSPasteboard.PasteboardType("public.utf16-plain-text")
    private static let utf16External = NSPasteboard.PasteboardType("public.utf16-external-plain-text")
    static let types: [NSPasteboard.PasteboardType] = [.string, utf16External, utf16, .rtf, .html, .rtfd, .fileURL, .URL]
    static let sqlTypes = types.map { "'" + $0.rawValue + "'" }.joined(separator: ", ")

    static let sqlPriority = types.enumerated().map { "WHEN '" + $1.rawValue + "' THEN " + String($0) }.joined(separator: " ")

    static func string(from data: Data, type: NSPasteboard.PasteboardType) -> String? {
        switch type {
        case .string, .URL:
            return String(data: data, encoding: .utf8)
        case utf16External:
            return String(data: data, encoding: .utf16)
        case utf16:
            return String(data: data, encoding: .utf16LittleEndian)
        case .fileURL:
            guard let url = String(data: data, encoding: .utf8).flatMap(URL.init(string:)), url.isFileURL else { return nil }
            return url.path
        case .rtf, .rtfd:
            let rich = type == .rtf ? NSAttributedString(rtf: data, documentAttributes: nil)
                                   : NSAttributedString(rtfd: data, documentAttributes: nil)
            return rich?.string.replacingOccurrences(of: "\u{fffc}", with: "")
        case .html:
            return htmlText(data)
        default:
            return nil
        }
    }

    // Read HTML as a local document tree so stripping formatting never fetches linked resources.
    private static func htmlText(_ data: Data) -> String? {
        let options: XMLNode.Options = [.documentTidyHTML, .nodeLoadExternalEntitiesNever]
        let document: XMLDocument?
        if let html = String(data: data, encoding: .utf8) {
            document = try? XMLDocument(xmlString: html, options: options)
        } else {
            document = try? XMLDocument(data: data, options: options)
        }
        guard let root = document?.rootElement() else { return nil }
        let blocks: Set<String> = ["p", "div", "section", "article", "li", "blockquote", "pre", "tr",
                                   "h1", "h2", "h3", "h4", "h5", "h6"]
        var result = ""
        var pendingBreak = false
        var separator = ""
        func isHTMLSpace(_ character: Character) -> Bool {
            character == " " || character == "\t" || character == "\r" || character == "\n" || character == "\r\n" || character == "\u{c}"
        }
        func append(_ node: XMLNode, preformatted: Bool) {
            if node.kind == .text {
                guard let value = node.stringValue, !value.isEmpty else { return }
                let text: String
                if preformatted {
                    text = value
                } else {
                    if let first = value.first, isHTMLSpace(first), separator.isEmpty { separator = " " }
                    text = value.split(whereSeparator: isHTMLSpace).joined(separator: " ")
                }
                guard !text.isEmpty else { return }
                if !result.isEmpty && !result.hasSuffix("\n") {
                    result += pendingBreak ? "\n" : separator
                }
                result += text
                pendingBreak = false
                separator = !preformatted && value.last.map(isHTMLSpace) == true ? " " : ""
                return
            }
            guard node.kind == .element else { return }
            let name = node.name?.lowercased() ?? ""
            if ["head", "script", "style", "template"].contains(name) { return }
            if name == "br" { result.append("\n"); pendingBreak = false; separator = ""; return }
            let block = blocks.contains(name)
            if block { pendingBreak = true }
            for child in node.children ?? [] { append(child, preformatted: preformatted || name == "pre") }
            if name == "td" || name == "th" { separator = "\t" }
            if block { pendingBreak = true }
        }
        append(root, preformatted: false)
        return result
    }
}

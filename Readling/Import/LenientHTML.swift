import Foundation

/// A forgiving scanner for HTML that strict XML parsing rejects (unclosed
/// tags, HTML entities, text/html spine items). It never resolves URLs or
/// embeds resources.
enum LenientHTML {
    private static let tagPattern = try! NSRegularExpression(pattern: #"<!--[\s\S]*?-->|<!\[CDATA\[([\s\S]*?)\]\]>|<[!?][^>]*>|<\s*(/?)\s*([A-Za-z][A-Za-z0-9:-]*)[^>]*>"#)
    private static let attributePattern = try! NSRegularExpression(
        pattern: #"([A-Za-z_:][-A-Za-z0-9_:.]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?"#)
    private static let mathEnd = try! NSRegularExpression(pattern: #"<\s*/\s*(?:[A-Za-z][A-Za-z0-9-]*:)?math\s*>"#, options: .caseInsensitive)
    /// Elements HTML writes without a closing tag.
    private static let voidElements: Set<String> = ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta",
                                                    "param", "source", "track", "wbr"]

    static func extract(_ html: String, context: ChapterRenderer.Context = .init()) throws -> (text: String, styles: [TextStyleRun], anchors: [String: Int]) {
        var renderer = ChapterRenderer(context: context)
        let source = html as NSString
        let body = source.range(of: "<body", options: .caseInsensitive)
        var cursor = body.location == NSNotFound ? 0 : body.location
        var skipping: [String] = []
        let matches = tagPattern.matches(in: html, range: NSRange(location: cursor, length: source.length - cursor))
        for (index, match) in matches.enumerated() {
            if index % 512 == 0 { try Task.checkCancellation() }
            if match.range.location < cursor { continue } // Inside a formula already read whole.
            if skipping.isEmpty {
                renderer.text(HTMLEntities.decode(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))))
            }
            cursor = NSMaxRange(match.range)
            if match.range(at: 1).location != NSNotFound, skipping.isEmpty {
                renderer.text(source.substring(with: match.range(at: 1)))
                continue
            }
            guard match.range(at: 3).location != NSNotFound else { continue }
            let name = source.substring(with: match.range(at: 3)).lowercased().split(separator: ":").last.map(String.init) ?? ""
            let closing = match.range(at: 2).length > 0
            let tag = source.substring(with: match.range)
            let selfClosing = tag.hasSuffix("/>") || voidElements.contains(name)
            if let open = skipping.last {
                if closing && name == open { skipping.removeLast() }
                else if !closing && !selfClosing && name == open { skipping.append(name) }
                continue
            }
            if name == "math", !closing, !selfClosing,
               let end = mathEnd.firstMatch(in: html, range: NSRange(location: cursor, length: source.length - cursor)) {
                // A formula is read as one tree; MathML is XML even in pages that otherwise aren't.
                let markup = source.substring(with: NSRange(location: match.range.location, length: NSMaxRange(end.range) - match.range.location))
                if let tree = try? XMLTree.parse(Data(markup.utf8)), let math = tree.children.first {
                    renderer.math(math)
                } else {
                    renderer.text(HTMLEntities.decode(markup.replacingOccurrences(of: #"<[^>]*>"#, with: " ", options: .regularExpression)))
                }
                cursor = NSMaxRange(end.range)
                continue
            }
            if closing {
                renderer.leave(name)
            } else if renderer.enter(name, attributes(in: tag)) {
                if selfClosing { renderer.leave(name) }
            } else if !selfClosing {
                skipping.append(name)
            }
        }
        if skipping.isEmpty {
            renderer.text(HTMLEntities.decode(source.substring(from: min(cursor, source.length))))
        }
        return renderer.finish()
    }

    /// Attributes of an opening tag, names lowercased, values with entities decoded.
    private static func attributes(in tag: String) -> [String: String] {
        guard tag.contains("="), let nameEnd = tag.firstIndex(where: { $0.isWhitespace }) else { return [:] }
        let rest = String(tag[nameEnd...]) as NSString
        var result: [String: String] = [:]
        for match in attributePattern.matches(in: rest as String, range: NSRange(location: 0, length: rest.length)) {
            let key = rest.substring(with: match.range(at: 1)).lowercased()
            let value = [2, 3, 4].map { match.range(at: $0) }.first { $0.location != NSNotFound }.map { rest.substring(with: $0) } ?? key
            result[key] = HTMLEntities.decode(value)
        }
        return result
    }
}

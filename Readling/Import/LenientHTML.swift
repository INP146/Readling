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

    /// Namespaces the tree declares on its root, so prefixed names WebKit's XML parser meets are bound.
    private static let namespaces = ["xmlns": "http://www.w3.org/1999/xhtml", "xmlns:epub": "http://www.idpf.org/2007/ops",
                                     "xmlns:xlink": "http://www.w3.org/1999/xlink"]
    /// Elements whose content is text, not markup.
    private static let rawTextElements: Set<String> = ["script", "style", "textarea", "title"]

    /// The page as a tree, for a document strict XML parsing refused: written back out, it is well-formed XHTML the
    /// reader's web view parses into exactly this tree, so the chapter's text (`DocumentText`) is the page's.
    /// Tags close what they match, implicitly closing anything left open inside; stray closing tags are dropped.
    /// Names lose their prefixes, which tag soup never declares, except the namespaces declared on the root.
    static func tree(_ html: String) throws -> XMLTree.Node {
        let document = XMLTree.Node(qualifiedName: "#document", attributes: [:])
        let root = XMLTree.Node(qualifiedName: "html", attributes: namespaces)
        document.content = [.node(root)]
        var stack = [root]
        func append(_ text: String) {
            let text = String(String.UnicodeScalarView(text.unicodeScalars.filter(isXMLCharacter)))
            guard !text.isEmpty, let node = stack.last else { return }
            if case .text(let existing)? = node.content.last {
                node.content[node.content.count - 1] = .text(existing + text)
            } else {
                node.content.append(.text(text))
            }
        }
        let source = html as NSString
        var cursor = 0
        let matches = tagPattern.matches(in: html, range: NSRange(location: 0, length: source.length))
        for (index, match) in matches.enumerated() {
            if index % 512 == 0 { try Task.checkCancellation() }
            if match.range.location < cursor { continue } // Inside raw text already taken whole.
            append(HTMLEntities.decode(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))))
            cursor = NSMaxRange(match.range)
            if match.range(at: 1).location != NSNotFound {
                append(source.substring(with: match.range(at: 1)))
                continue
            }
            guard match.range(at: 3).location != NSNotFound else { continue } // Comments, doctypes, instructions.
            let name = source.substring(with: match.range(at: 3)).lowercased().split(separator: ":").last.map(String.init) ?? ""
            guard !name.isEmpty else { continue }
            let tag = source.substring(with: match.range)
            if match.range(at: 2).length > 0 {
                if let open = stack.lastIndex(where: { $0.name == name }), open > 0 { stack.removeSubrange(open...) }
                continue
            }
            var attributes = attributes(in: tag).filter { key, _ in
                !key.contains(":") || key.hasPrefix("xml:") || key.hasPrefix("xlink:") || key.hasPrefix("epub:")
            }
            attributes = attributes.filter { $0.key != "xmlns" && !$0.key.hasPrefix("xmlns:") }
                .mapValues { String(String.UnicodeScalarView($0.unicodeScalars.filter(isXMLCharacter))) }
            if name == "html" {
                root.attributes.merge(attributes) { current, _ in current }
                continue
            }
            if name == "svg" { attributes["xmlns"] = "http://www.w3.org/2000/svg" }
            if name == "math" { attributes["xmlns"] = "http://www.w3.org/1998/Math/MathML" }
            let node = XMLTree.Node(qualifiedName: name, attributes: attributes)
            stack.last?.content.append(.node(node))
            if tag.hasSuffix("/>") || voidElements.contains(name) { continue }
            if rawTextElements.contains(name) {
                // Script and style hold text up to their own closing tag, markup-looking or not.
                let rest = NSRange(location: cursor, length: source.length - cursor)
                let end = source.range(of: "</\(name)", options: .caseInsensitive, range: rest)
                let stop = end.location == NSNotFound ? source.length : end.location
                stack.append(node)
                append(source.substring(with: NSRange(location: cursor, length: stop - cursor)))
                stack.removeLast()
                if end.location == NSNotFound {
                    cursor = source.length
                } else {
                    let close = source.range(of: ">", range: NSRange(location: stop, length: source.length - stop))
                    cursor = close.location == NSNotFound ? source.length : NSMaxRange(close)
                }
                continue
            }
            guard stack.count < 96 else { continue }
            stack.append(node)
        }
        append(HTMLEntities.decode(source.substring(from: min(cursor, source.length))))
        return document
    }

    /// Characters XML 1.0 allows in a document.
    private static func isXMLCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x9, 0xA, 0xD, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: true
        default: false
        }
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

import Foundation
import SwiftSoup

/// HTML that strict XML parsing rejects (unclosed tags, HTML entities, text/html spine items), read without
/// resolving URLs or embedding resources. `tree` is what the reader shows and counts text in; `extract` is the
/// scanner the old TextKit rendering of EPUBs used, and goes with it.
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
    private static let namespaces = ["xmlns": xhtml, "xmlns:epub": "http://www.idpf.org/2007/ops",
                                     "xmlns:xlink": "http://www.w3.org/1999/xlink"]
    private static let xhtml = "http://www.w3.org/1999/xhtml"
    /// Elements nested deeper than this are left out and their content kept in the element they were in. It is the
    /// depth `XMLTree` reads a strict document to, well within what WebKit's XML parser accepts (256).
    static let maximumDepth = 95

    /// The page as a tree, for a document strict XML parsing refused: written back out, it is well-formed XHTML the
    /// reader's web view parses into exactly this tree, so the chapter's text (`DocumentText`) is the page's.
    ///
    /// The tree is the one a browser would build: SwiftSoup parses by the HTML standard's rules (a `<p>` ends the
    /// paragraph before it, cells and list items end each other, misnested formatting is put right). What XML can't
    /// hold is then left out: comments and doctypes, characters XML forbids, prefixes tag soup never declares (but
    /// the ones declared on the root), names that aren't XML names. SwiftSoup reads inline SVG and MathML as HTML,
    /// so they get their namespaces and SVG's mixed-case names back here, as the standard's tree builder would give
    /// them.
    static func tree(_ html: String) throws -> XMLTree.Node {
        let parsed = try SwiftSoup.parse(html)
        let document = XMLTree.Node(qualifiedName: "#document", attributes: [:])
        let root = XMLTree.Node(qualifiedName: "html", attributes: namespaces)
        document.content = [.node(root)]

        func append(_ text: String, to node: XMLTree.Node) {
            let text = String(String.UnicodeScalarView(text.unicodeScalars.filter(isXMLCharacter)))
            guard !text.isEmpty else { return }
            if case .text(let existing)? = node.content.last {
                node.content[node.content.count - 1] = .text(existing + text)
            } else {
                node.content.append(.text(text))
            }
        }

        /// The children of one parsed element, and the tree node they go into. Kept on a stack of our own: tag soup
        /// can nest far deeper than a thread's stack can recurse.
        struct Frame {
            let nodes: [SwiftSoup.Node]
            var next = 0
            let target: XMLTree.Node
            let depth: Int
            let space: Space
            /// HTML inside SVG or MathML (`foreignObject`, `annotation-xml`): each element says so itself.
            let declaresHTML: Bool
        }
        var stack: [Frame] = []
        for node in parsed.getChildNodes() {
            guard let element = node as? SwiftSoup.Element, element.tagNameNormal() == "html" else { continue }
            root.attributes.merge(Self.attributes(of: element, in: .html)) { current, _ in current }
            stack.append(Frame(nodes: element.getChildNodes(), target: root, depth: 1, space: .html, declaresHTML: false))
            break
        }
        var visited = 0
        while var frame = stack.popLast() {
            guard frame.next < frame.nodes.count else { continue }
            let node = frame.nodes[frame.next]
            frame.next += 1
            stack.append(frame)
            visited += 1
            if visited % 512 == 0 { try Task.checkCancellation() }
            if let text = node as? TextNode {
                append(text.getWholeText(), to: frame.target)
                continue
            }
            if let data = node as? DataNode {
                append(data.getWholeData(), to: frame.target) // The text of a script or style.
                continue
            }
            guard let element = node as? SwiftSoup.Element else { continue } // Comments, doctypes, declarations.
            var name = element.tagNameNormal().split(separator: ":").last.map(String.init) ?? ""
            // The space the element itself is in, and the one its content is in.
            var own = frame.space
            if own == .html, name == "svg" { own = .svg }
            if own == .html, name == "math" { own = .math }
            var inside = own
            var attributes = Self.attributes(of: element, in: own)
            var declaresHTML = false
            switch own {
            case .html:
                if frame.declaresHTML { attributes["xmlns"] = xhtml }
            case .svg:
                if frame.space == .html { attributes["xmlns"] = "http://www.w3.org/2000/svg" }
                if ["foreignobject", "desc", "title"].contains(name) { inside = .html; declaresHTML = true }
                name = svgElementNames[name] ?? name
            case .math:
                if frame.space == .html { attributes["xmlns"] = "http://www.w3.org/1998/Math/MathML" }
                if name == "annotation-xml" { inside = .html; declaresHTML = true }
            }
            // An element XML can't name, or one nested too deep, is left out; what is in it stays, where it was.
            guard isXMLName(name), name != "html", frame.depth < maximumDepth else {
                stack.append(Frame(nodes: element.getChildNodes(), target: frame.target, depth: frame.depth, space: frame.space,
                                   declaresHTML: frame.declaresHTML))
                continue
            }
            let made = XMLTree.Node(qualifiedName: name, attributes: attributes)
            frame.target.content.append(.node(made))
            stack.append(Frame(nodes: element.getChildNodes(), target: made, depth: frame.depth + 1, space: inside, declaresHTML: declaresHTML))
        }
        return document
    }

    /// An element's attributes as XML can hold them: no namespace declarations (the tree makes its own), no
    /// prefixes but the ones the root declares, no names or characters XML forbids.
    private static func attributes(of element: SwiftSoup.Element, in space: Space) -> [String: String] {
        var result: [String: String] = [:]
        for attribute in element.getAttributes()?.asList() ?? [] {
            var key = attribute.getKey().lowercased()
            guard key != "xmlns", !key.hasPrefix("xmlns:") else { continue }
            if let colon = key.firstIndex(of: ":") {
                guard ["xml", "xlink", "epub"].contains(String(key[..<colon])), isXMLName(String(key[key.index(after: colon)...])) else { continue }
            } else {
                guard isXMLName(key) else { continue }
                if space == .svg { key = svgAttributeNames[key] ?? key }
                if space == .math, key == "definitionurl" { key = "definitionURL" }
            }
            guard result[key] == nil else { continue }
            result[key] = String(String.UnicodeScalarView(attribute.getValue().unicodeScalars.filter(isXMLCharacter)))
        }
        return result
    }

    private enum Space { case html, svg, math }

    /// Names as tag soup can have them and XML accepts; none of the books' names need more than ASCII.
    private static func isXMLName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first.isASCII, first == "_" || CharacterSet.letters.contains(first) else { return false }
        return name.unicodeScalars.allSatisfy { $0.isASCII && ($0 == "_" || $0 == "-" || $0 == "." || CharacterSet.alphanumerics.contains($0)) }
    }

    /// SVG's mixed-case names, which an HTML parser reads in lower case and XML tells apart (the HTML standard's
    /// tables for foreign content).
    private static let svgElementNames = byLowercase([
        "altGlyph", "altGlyphDef", "altGlyphItem", "animateColor", "animateMotion", "animateTransform", "clipPath", "feBlend",
        "feColorMatrix", "feComponentTransfer", "feComposite", "feConvolveMatrix", "feDiffuseLighting", "feDisplacementMap",
        "feDistantLight", "feDropShadow", "feFlood", "feFuncA", "feFuncB", "feFuncG", "feFuncR", "feGaussianBlur", "feImage",
        "feMerge", "feMergeNode", "feMorphology", "feOffset", "fePointLight", "feSpecularLighting", "feSpotLight", "feTile",
        "feTurbulence", "foreignObject", "glyphRef", "linearGradient", "radialGradient", "textPath"])
    private static let svgAttributeNames = byLowercase([
        "attributeName", "attributeType", "baseFrequency", "baseProfile", "calcMode", "clipPathUnits", "diffuseConstant", "edgeMode",
        "filterUnits", "glyphRef", "gradientTransform", "gradientUnits", "kernelMatrix", "kernelUnitLength", "keyPoints", "keySplines",
        "keyTimes", "lengthAdjust", "limitingConeAngle", "markerHeight", "markerUnits", "markerWidth", "maskContentUnits", "maskUnits",
        "numOctaves", "pathLength", "patternContentUnits", "patternTransform", "patternUnits", "pointsAtX", "pointsAtY", "pointsAtZ",
        "preserveAlpha", "preserveAspectRatio", "primitiveUnits", "refX", "refY", "repeatCount", "repeatDur", "requiredExtensions",
        "requiredFeatures", "specularConstant", "specularExponent", "spreadMethod", "startOffset", "stdDeviation", "stitchTiles",
        "surfaceScale", "systemLanguage", "tableValues", "targetX", "targetY", "textLength", "viewBox", "viewTarget",
        "xChannelSelector", "yChannelSelector", "zoomAndPan"])

    private static func byLowercase(_ names: [String]) -> [String: String] {
        Dictionary(names.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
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

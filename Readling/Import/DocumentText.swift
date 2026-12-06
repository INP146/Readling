import Foundation

/// The text of a chapter document as the reader's web view holds it: every text node under `<body>`, in document
/// order, run together as they are: no separators added, no white space collapsed, nothing in `script`, `style` or
/// `template`. Reading places, saved words, search results and link anchors all count UTF-16 offsets in this text.
///
/// The reader's script walks the page's DOM by the same rule (`readling.js`, `domText`), so an offset means the same
/// place on both sides; `DocumentTextTests` holds the two to each other in a real web view. The page is our own
/// serialization of the stored tree, parsed by WebKit as XML, so its text nodes are the tree's.
enum DocumentText {
    /// Elements whose text is never shown. Matched by local name exactly as written, as the script's `localName`
    /// does: the page is XML, where `<Style>` is not a style sheet and its text is shown.
    static let skippedElements: Set<String> = ["script", "style", "template"]

    struct Extracted: Equatable {
        var text: String
        /// Element ids (and old-style `<a name>`) and the offset where each element's text starts.
        var anchors: [String: Int]
        /// Whether the body shows anything at all: text other than white space, or a picture.
        var hasContent: Bool
    }

    /// Elements laid out as blocks by default. Matched by local name exactly as written: under XML, `<P>` is not a
    /// paragraph. Replaced elements that sit in a line (`img`, `svg`, `math`) are not among them.
    static let blockElements: Set<String> = [
        "address", "article", "aside", "blockquote", "br", "caption", "center", "dd", "details", "dialog", "dir",
        "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6",
        "header", "hgroup", "hr", "legend", "li", "main", "menu", "nav", "ol", "p", "pre", "section", "summary",
        "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul",
    ]

    /// Elements whose white space is shown as written, so nothing is put inside them.
    static let preformattedElements: Set<String> = ["pre", "textarea", "listing", "xmp", "plaintext"]

    /// Puts a line break between blocks that meet with no white space between them, so the words on either side
    /// don't run together in the text (`<h1>One</h1><p>Alice` would count `OneAlice`). The page shows white space
    /// between blocks as nothing, as it does for the line breaks most books already have there. Only ever done to
    /// the page's copy of a document: the stored tree stays as the book had it.
    ///
    /// A book whose style sheet lays these elements out in a line, or keeps their white space, shows the break as a
    /// space; the same as when its source file has one there.
    static func separateBlocks(in document: XMLTree.Node) {
        /// Where the first boundary since the last text was: the parent and the index in its content.
        var pending: (parent: XMLTree.Node, index: Int)?
        var previousIsText = false
        var insertions: [(parent: XMLTree.Node, index: Int)] = []
        func boundary(_ parent: XMLTree.Node, _ index: Int) {
            if previousIsText && pending == nil { pending = (parent, index) }
        }
        func walk(_ node: XMLTree.Node, preformatted: Bool) {
            for (index, part) in node.content.enumerated() {
                switch part {
                case .text(let value):
                    guard let first = value.first else { continue }
                    if let at = pending, !first.isWhitespace { insertions.append(at) }
                    pending = nil
                    previousIsText = !(value.last?.isWhitespace ?? true)
                case .node(let child):
                    guard !skippedElements.contains(child.name) else { continue }
                    let block = !preformatted && blockElements.contains(child.name)
                    if block { boundary(node, index) }
                    walk(child, preformatted: preformatted || preformattedElements.contains(child.name))
                    if block { boundary(node, index + 1) }
                case .comment, .instruction:
                    break
                }
            }
        }
        walk(root(of: document), preformatted: false)
        // Later insertions first, so the indices of earlier ones in the same parent still hold.
        for (parent, index) in insertions.reversed() {
            parent.content.insert(.text("\n"), at: index)
        }
    }

    /// The element the text is counted from: the body, or the whole document when it has none.
    static func root(of document: XMLTree.Node) -> XMLTree.Node {
        document.name == "body" ? document : document.descendants("body").first ?? document
    }

    static func extract(_ document: XMLTree.Node) -> Extracted {
        var text = ""
        var length = 0
        var anchors: [String: Int] = [:]
        var pictures = false
        func walk(_ node: XMLTree.Node) {
            guard !skippedElements.contains(node.name) else { return }
            let name = node.name.lowercased()
            if ["img", "image", "svg", "video", "math", "object", "canvas"].contains(name) { pictures = true }
            for key in ["id", "name"] where key == "id" || name == "a" {
                if let value = node.attribute(key), !value.isEmpty, anchors[value] == nil { anchors[value] = length }
            }
            for part in node.content {
                switch part {
                case .text(let value):
                    text += value
                    length += value.utf16.count
                case .node(let child):
                    walk(child)
                case .comment, .instruction:
                    break
                }
            }
        }
        walk(root(of: document))
        let visible = text.contains { !$0.isWhitespace }
        return Extracted(text: text, anchors: anchors, hasContent: visible || pictures)
    }
}

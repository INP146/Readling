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

import Foundation

/// Turns HTML elements into text and styles. The strict (XML tree) and lenient
/// (tag soup) readers both drive it, so an element means the same thing in both.
/// It copies text, a few structural tags, links and image references; the rest
/// of a document is kept elsewhere (see `BookPackage`), not drawn.
struct ChapterRenderer {
    struct Context {
        /// Package path of the document being read; links and images are relative to it.
        var documentPath = ""
        /// Stored file name of the image at a package path, if the book has one this app can draw.
        var imageFile: (String) -> String? = { _ in nil }
        /// A reference relative to a package path, resolved to a package path; nil when it is unusable.
        var resolve: (_ reference: String, _ base: String) -> String? = { _, _ in nil }
    }

    /// Elements left out. `math` is drawn, but from its whole subtree (see `math(_:)`), never element by element.
    static let hidden: Set<String> = ["script", "style", "head", "title", "iframe", "object", "embed", "svg", "math",
                                      "audio", "video", "canvas", "form", "noscript", "template", "button", "select",
                                      "rt", "rp"]
    static let blocks: Set<String> = ["p", "div", "section", "article", "aside", "header", "footer", "blockquote", "li",
                                      "ul", "ol", "dl", "dt", "dd", "table", "tr", "caption", "figure", "figcaption",
                                      "h1", "h2", "h3", "h4", "h5", "h6", "hr", "pre", "body", "nav", "main",
                                      "center", "address", "details", "summary"]

    private(set) var builder = ChapterTextBuilder()
    private let context: Context
    private var elements: [Open] = []
    private var lists: [ListState] = []
    private var preformatted = 0
    /// Tables being read, innermost last. A table inside a cell is read as lines of that cell instead.
    private var tables: [TableState] = []
    /// How many table cells the text is inside. Blocks there break lines rather than paragraphs, so a row stays one paragraph.
    private var cellDepth = 0
    private var quoteDepth = 0
    /// How many code elements the text is inside; TeX written there is shown as written.
    private var codeDepth = 0

    private struct Open {
        var name: String
        var pushed: [(style: TextStyleRun.Style, value: String?)] = []
        var isList = false
        var isPre = false
        var isTable = false
        var isRow = false
        var isCell = false
        var isQuote = false
        var isCode = false
    }

    private struct ListState {
        var marker: ListMarker
        var counter: Int
    }

    private struct TableState {
        /// Each row's cells, as column spans.
        var rows: [[Int]] = []
        /// Where the first row starts; a caption before it is not part of the grid.
        var start: Int?
        var rowStart: Int?
        var cells: [Int] = []
    }

    private var inCell: Bool { cellDepth > 0 }

    init(context: Context = Context()) { self.context = context }

    /// Opens an element. Returns false when it and everything inside it stay out of the
    /// text; the caller then skips the content and does not call `leave`.
    mutating func enter(_ rawName: String, _ attributes: [String: String] = [:]) -> Bool {
        let name = rawName.lowercased()
        let css = Self.declarations(attributes["style"])
        if Self.hidden.contains(name) || attributes["hidden"] != nil || css["display"] == "none" { return false }
        var element = Open(name: name)
        if let id = attributes["id"] ?? (name == "a" ? attributes["name"] : nil), !id.isEmpty { builder.anchor(id) }
        if Self.blocks.contains(name) { blockBreak() }
        switch name {
        case "br": builder.lineBreak()
        case "img": image(attributes)
        case "hr": if !inCell { builder.attachment(.rule) }
        case "em", "i", "cite", "var", "dfn": push(.italic, into: &element)
        case "strong", "b", "dt": push(.bold, into: &element)
        case "q":
            builder.append(quoteDepth % 2 == 0 ? "“" : "‘")
            quoteDepth += 1
            element.isQuote = true
        case "sup": push(.sup, into: &element)
        case "sub": push(.sub, into: &element)
        case "code", "kbd", "samp", "tt":
            push(.code, into: &element)
            codeDepth += 1
            element.isCode = true
        case "s", "strike", "del": push(.strike, into: &element)
        case "pre":
            push(.code, into: &element)
            preformatted += 1
            element.isPre = true
        // Paragraph-level styles would restyle a whole table row, so inside a cell only their inline part is kept.
        case "h1", "h2", "h3", "h4", "h5", "h6":
            if inCell { push(.bold, into: &element) } else { push(.heading, value: String(name.dropFirst()), into: &element) }
        case "blockquote", "dd": if !inCell { push(.quote, into: &element) }
        case "center", "figcaption", "caption": if !inCell { push(.center, into: &element) }
        case "ul", "ol":
            let start = (attributes["start"].flatMap { Int($0) } ?? 1) - 1
            let marker = ListMarker(type: attributes["type"], css: css["list-style-type"] ?? css["list-style"], ordered: name == "ol",
                                    depth: lists.count)
            lists.append(ListState(marker: marker, counter: start))
            element.isList = true
        case "li":
            if !inCell { push(.list, into: &element) }
            if let marker = listMarker(value: attributes["value"].flatMap { Int($0) }) { builder.marker(marker) }
        case "a":
            if let target = link(attributes) { push(.link, value: target, into: &element) }
        case "table":
            if !inCell {
                tables.append(TableState())
                element.isTable = true
            }
        case "tr":
            closeImplied { $0.isRow }
            if !inCell, !tables.isEmpty {
                startRow()
                element.isRow = true
            }
        case "td", "th":
            closeImplied { $0.isCell }
            if !inCell, !tables.isEmpty {
                if tables[tables.count - 1].rowStart == nil { startRow() } // A cell outside any row starts one.
                if !tables[tables.count - 1].cells.isEmpty { builder.cellBreak() }
                tables[tables.count - 1].cells.append(min(50, max(1, attributes["colspan"].flatMap { Int($0) } ?? 1)))
                cellDepth += 1
                element.isCell = true
            } else {
                builder.append(" ") // A cell of a table inside a cell, or of no table at all: just keep words apart.
            }
            if name == "th" { push(.bold, into: &element) }
        default: break
        }
        // Inline CSS and the old align attribute cover most of what books say about emphasis and alignment.
        if css["font-style"] == "italic" || css["font-style"] == "oblique" { push(.italic, into: &element) }
        if let weight = css["font-weight"], weight == "bold" || weight == "bolder" || (Int(weight) ?? 0) >= 600 { push(.bold, into: &element) }
        if css["vertical-align"] == "super" { push(.sup, into: &element) }
        if css["vertical-align"] == "sub" { push(.sub, into: &element) }
        if Self.blocks.contains(name), !inCell, !["center", "table", "tr"].contains(name),
           css["text-align"] == "center" || attributes["align"]?.lowercased() == "center" {
            push(.center, into: &element)
        }
        elements.append(element)
        return true
    }

    /// Closes the nearest open element with this name, and any left open inside it.
    mutating func leave(_ rawName: String) {
        let name = rawName.lowercased()
        guard let index = elements.lastIndex(where: { $0.name == name }) else { return }
        while elements.count > index { close(elements.removeLast()) }
    }

    mutating func text(_ string: String) {
        if preformatted > 0 { builder.appendPreformatted(string); return }
        guard codeDepth == 0, string.contains("\\(") || string.contains("\\[") || string.contains("$$") else {
            builder.append(string)
            return
        }
        // Books made for MathJax (pandoc's --mathjax, pages saved from the web) keep formulas as TeX between
        // delimiters, typeset only when shown. A single $ is left alone: in prose it is far more often money.
        var rest = Substring(string)
        while let found = Self.nextTeX(in: rest) {
            builder.append(String(rest[..<found.range.lowerBound]))
            if MathML.typesets(found.tex) {
                formula(latex: found.tex, text: found.tex, block: found.display)
            } else {
                builder.append(String(rest[found.range]))
            }
            rest = rest[found.range.upperBound...]
        }
        builder.append(String(rest))
    }

    /// The first formula between TeX delimiters: \( \) inline, \[ \] or $$ $$ on a line of its own.
    private static func nextTeX(in text: Substring) -> (range: Range<Substring.Index>, tex: String, display: Bool)? {
        var search = text.startIndex
        while search < text.endIndex {
            let opens = [("\\(", "\\)", false), ("\\[", "\\]", true), ("$$", "$$", true)].compactMap { open, close, display in
                text.range(of: open, range: search..<text.endIndex).map { ($0, close, display) }
            }
            guard let (open, close, display) = opens.min(by: { $0.0.lowerBound < $1.0.lowerBound }) else { return nil }
            guard let end = text.range(of: close, range: open.upperBound..<text.endIndex) else { return nil }
            let tex = text[open.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !tex.isEmpty { return (open.lowerBound..<end.upperBound, tex, display) }
            search = end.upperBound
        }
        return nil
    }

    /// A `math` element, read whole. A formula that stands as its own block (display="block") gets a paragraph
    /// of its own; one that can't be typeset keeps its text.
    mutating func math(_ node: XMLTree.Node) {
        if let id = node.attribute("id"), !id.isEmpty { builder.anchor(id) }
        let formula = MathML.formula(node)
        guard let latex = formula.latex else {
            builder.append(" " + formula.text + " ")
            return
        }
        self.formula(latex: latex, text: formula.text, block: node.attribute("display") == "block" || node.attribute("mode") == "display")
    }

    private mutating func formula(latex: String, text: String, block: Bool) {
        if block { blockBreak() }
        builder.attachment(.math, value: latex, alt: text.isEmpty ? nil : text)
        if block { blockBreak() }
    }

    /// A picture the document draws without an `img` element, such as a cover inside an `svg`.
    mutating func image(reference: String, alt: String?) {
        guard let path = context.resolve(reference, context.documentPath), let file = context.imageFile(path) else { return }
        builder.image(file: file, alt: alt?.isEmpty == false ? alt : nil)
    }

    func finish() -> (text: String, styles: [TextStyleRun], anchors: [String: Int]) { builder.finish() }

    // MARK: Elements

    private mutating func push(_ style: TextStyleRun.Style, value: String? = nil, into element: inout Open) {
        element.pushed.append((style, value))
        builder.push(style, value: value)
    }

    private mutating func close(_ element: Open) {
        if element.isQuote {
            quoteDepth = max(0, quoteDepth - 1)
            builder.append(quoteDepth % 2 == 0 ? "”" : "’")
        }
        for (style, value) in element.pushed.reversed() { builder.pop(style, value: value) }
        if element.isPre { preformatted = max(0, preformatted - 1) }
        if element.isCode { codeDepth = max(0, codeDepth - 1) }
        if element.isList, !lists.isEmpty { lists.removeLast() }
        if element.isCell { cellDepth = max(0, cellDepth - 1) }
        if Self.blocks.contains(element.name) { blockBreak() }
        if element.isRow { endRow() }
        if element.isTable {
            endRow()
            if let table = tables.popLast(), let start = table.start, !table.rows.isEmpty {
                builder.addRun(.table, from: start, value: TableShape(rows: table.rows).value)
            }
        }
    }

    /// HTML lets a row or cell end where the next one starts (`<td>a<td>b`). Strict XHTML never leaves one open,
    /// so this only matters for tag soup. A cell is closed only when it belongs to the innermost table, not when a
    /// table nested inside it is open.
    private mutating func closeImplied(_ matches: (Open) -> Bool) {
        guard let index = elements.lastIndex(where: matches),
              index > (elements.lastIndex { $0.name == "table" } ?? -1) else { return }
        while elements.count > index { close(elements.removeLast()) }
    }

    /// Ends a block: a new paragraph, or inside a table cell, a new line of that cell.
    private mutating func blockBreak() {
        if inCell { builder.lineBreak() } else { builder.paragraphBreak() }
    }

    private mutating func startRow() {
        endRow()
        builder.paragraphBreak()
        tables[tables.count - 1].rowStart = builder.position
        tables[tables.count - 1].cells = []
    }

    /// Closes the open row of the innermost table. A row that came to nothing leaves no paragraph, so it isn't counted.
    private mutating func endRow() {
        guard let last = tables.indices.last, let rowStart = tables[last].rowStart else { return }
        builder.paragraphBreak()
        if builder.position > rowStart {
            tables[last].rows.append(tables[last].cells)
            if tables[last].start == nil { tables[last].start = rowStart }
        }
        tables[last].rowStart = nil
        tables[last].cells = []
    }

    private mutating func image(_ attributes: [String: String]) {
        guard let source = attributes["src"] else { return }
        image(reference: source, alt: attributes["alt"])
    }

    /// The next item's marker, or nil for lists drawn without one.
    private mutating func listMarker(value: Int?) -> String? {
        guard !lists.isEmpty else { return "•\u{00A0}" }
        let last = lists.count - 1
        if let value { lists[last].counter = value - 1 }
        lists[last].counter += 1
        return lists[last].marker.text(for: lists[last].counter).map { $0 + "\u{00A0}" }
    }

    /// The target of a link: a web address, or "package/path.xhtml#id" for somewhere in the book.
    private func link(_ attributes: [String: String]) -> String? {
        guard let href = attributes["href"]?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty else { return nil }
        if let scheme = href.range(of: #"^[A-Za-z][A-Za-z0-9+.\-]*:"#, options: .regularExpression) {
            return ["http", "https", "mailto"].contains(href[scheme].dropLast().lowercased()) ? href : nil
        }
        guard let path = context.resolve(href, context.documentPath) else { return nil }
        guard let hash = href.firstIndex(of: "#") else { return path }
        let fragment = String(href[href.index(after: hash)...])
        return fragment.isEmpty ? path : "\(path)#\(fragment.removingPercentEncoding ?? fragment)"
    }

    /// `font-style: italic; text-align: center` as ["font-style": "italic", …], values lowercased.
    private static func declarations(_ style: String?) -> [String: String] {
        guard let style, style.contains(":") else { return [:] }
        var result: [String: String] = [:]
        for declaration in style.split(separator: ";") {
            let parts = declaration.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            result[parts[0].trimmingCharacters(in: .whitespaces).lowercased()] =
                parts[1].trimmingCharacters(in: .whitespaces).lowercased()
        }
        return result
    }
}

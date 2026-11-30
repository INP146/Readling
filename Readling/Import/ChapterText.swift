import Foundation

/// Builds canonical chapter text plus style runs. Every source format
/// (EPUB XHTML, tag-soup HTML, TXT, the bundled sample) goes through here, so
/// paragraph and whitespace rules are identical everywhere.
struct ChapterTextBuilder {
    static let lineSeparator = "\u{2028}"
    /// Stands for an inline image; a style run names the image itself.
    static let attachment = "\u{FFFC}"

    private struct StyleKey: Hashable {
        var style: TextStyleRun.Style
        var value: String?
    }

    private(set) var text = ""
    private var length = 0
    private var styles: [TextStyleRun] = []
    /// Index of the latest run for each open style, so a run can grow instead of restarting.
    private var lastRun: [StyleKey: Int] = [:]
    private var open: [StyleKey] = []
    private var atLineStart = true
    private var pendingSpace = false
    /// Ids waiting for the next character, which is where they point.
    private var pendingAnchors: [String] = []
    private var anchors: [String: Int] = [:]

    var isEmpty: Bool { length == 0 }
    /// Where the next character will go, in UTF-16 units.
    var position: Int { length }

    /// Everything emitted until the matching `pop` carries this style.
    mutating func push(_ style: TextStyleRun.Style, value: String? = nil) {
        open.append(StyleKey(style: style, value: value))
    }

    mutating func pop(_ style: TextStyleRun.Style, value: String? = nil) {
        if let index = open.lastIndex(of: StyleKey(style: style, value: value)) { open.remove(at: index) }
    }

    /// Marks where an element with this id starts. The first definition of an id wins.
    mutating func anchor(_ id: String) {
        guard anchors[id] == nil, !pendingAnchors.contains(id) else { return }
        pendingAnchors.append(id)
    }

    /// Appends inline text, collapsing whitespace runs to one space.
    mutating func append(_ raw: String) {
        var word = ""
        for character in raw {
            if character.isWhitespace && character != "\u{00A0}" {
                if !word.isEmpty { emit(word); word = "" }
                pendingSpace = true
            } else {
                word.append(character)
            }
        }
        if !word.isEmpty { emit(word) }
    }

    /// Appends preformatted text, keeping spaces and turning newlines into line breaks.
    mutating func appendPreformatted(_ raw: String) {
        for (index, line) in raw.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if index > 0 { lineBreak() }
            if !line.isEmpty { emit(String(line), keepSpaces: true) }
        }
    }

    /// An image takes one character, like a very large word.
    mutating func image(file: String, alt: String?) {
        attachment(.image, value: file, alt: alt)
    }

    /// One attachment character (an image, a formula, a rule) with a run of its own; attachments never merge with
    /// their neighbours.
    mutating func attachment(_ style: TextStyleRun.Style, value: String? = nil, alt: String? = nil) {
        if pendingSpace && !atLineStart { raw(" ", styled: true, extendOnly: true) }
        pendingSpace = false
        atLineStart = false
        resolveAnchors()
        let start = length
        raw(Self.attachment, styled: true)
        styles.append(TextStyleRun(location: start, length: 1, style: style, value: value, alt: alt))
    }

    /// A run for text already written, for structure known only once it ends, such as a table's.
    mutating func addRun(_ style: TextStyleRun.Style, from start: Int, value: String? = nil) {
        guard length > start else { return }
        styles.append(TextStyleRun(location: start, length: length - start, style: style, value: value))
    }

    /// Moves to the next table cell: always a tab, even after an empty cell, so cells keep their columns.
    mutating func cellBreak() {
        trimLineEnds()
        resolveAnchors()
        raw("\t")
        atLineStart = true
        pendingSpace = false
    }

    /// A list item's bullet or number. The item's text follows it directly.
    mutating func marker(_ string: String) {
        pendingSpace = false
        atLineStart = false
        resolveAnchors()
        raw(string, styled: true)
        atLineStart = true
    }

    mutating func lineBreak() {
        guard !isEmpty, !atLineStart else { return }
        raw(Self.lineSeparator)
        atLineStart = true
        pendingSpace = false
    }

    mutating func paragraphBreak() {
        pendingSpace = false
        guard !isEmpty else { return }
        trimLineEnds(tabs: true)
        if !text.hasSuffix("\n") { raw("\n") }
        atLineStart = true
    }

    /// Drops line breaks (and, ending a paragraph, empty cells' tabs) left at the end by blocks that just closed.
    private mutating func trimLineEnds(tabs: Bool = false) {
        var trimmed = false
        while text.hasSuffix(Self.lineSeparator) || (tabs && text.hasSuffix("\t")) {
            text.removeLast()
            length -= 1
            trimmed = true
        }
        guard trimmed else { return }
        while let last = styles.last, last.location >= length { styles.removeLast() }
        for index in styles.indices where NSMaxRange(styles[index].range) > length {
            styles[index].length = length - styles[index].location
        }
    }

    func finish() -> (text: String, styles: [TextStyleRun], anchors: [String: Int]) {
        var text = text
        var length = length
        while let last = text.last, last == "\n" || last == "\u{2028}" || last == "\t" {
            text.removeLast()
            length -= 1
        }
        let styles = styles.compactMap { run -> TextStyleRun? in
            var run = run
            run.length = min(run.length, length - run.location)
            return run.length > 0 ? run : nil
        }
        var anchors = anchors
        for id in pendingAnchors where anchors[id] == nil { anchors[id] = length }
        return (text, styles, anchors.mapValues { min($0, length) })
    }

    private mutating func emit(_ word: String, keepSpaces: Bool = false) {
        // A space continues runs that are already open but never starts one,
        // so "The <em>second</em>" styles "second", not " second".
        if pendingSpace && !atLineStart && !keepSpaces { raw(" ", styled: true, extendOnly: true) }
        pendingSpace = false
        atLineStart = false
        resolveAnchors()
        raw(word, styled: true)
    }

    private mutating func resolveAnchors() {
        guard !pendingAnchors.isEmpty else { return }
        for id in pendingAnchors where anchors[id] == nil { anchors[id] = length }
        pendingAnchors.removeAll()
    }

    private mutating func raw(_ string: String, styled: Bool = false, extendOnly: Bool = false) {
        let count = string.utf16.count
        if styled {
            for index in open.indices where !open[..<index].contains(open[index]) {
                let key = open[index]
                if let last = lastRun[key], last < styles.count, styles[last].style == key.style, styles[last].value == key.value,
                   styles[last].location + styles[last].length == length {
                    styles[last].length += count
                } else if !extendOnly {
                    lastRun[key] = styles.count
                    styles.append(TextStyleRun(location: length, length: count, style: key.style, value: key.value))
                }
            }
        }
        text += string
        length += count
    }
}

/// How a list numbers or marks its items, from HTML's `type` attribute or CSS `list-style-type`.
enum ListMarker: Equatable {
    /// `hidden` rather than `none`, which reads as `Optional.none` wherever a marker is optional.
    case hidden, disc, circle, square, decimal, lowerAlpha, upperAlpha, lowerRoman, upperRoman

    init(type: String?, css: String?, ordered: Bool, depth: Int) {
        let bullets: [ListMarker] = [.disc, .circle, .square]
        let fallback: ListMarker = ordered ? .decimal : bullets[min(depth, 2)]
        // `list-style` may hold several values, such as "lower-roman inside".
        let words = (css ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
        if let named = words.lazy.compactMap(Self.css).first {
            self = named
        } else {
            switch type?.trimmingCharacters(in: .whitespaces) {
            case "1": self = .decimal
            case "a": self = .lowerAlpha
            case "A": self = .upperAlpha
            case "i": self = .lowerRoman
            case "I": self = .upperRoman
            case let value?: self = Self.css(value.lowercased()) ?? fallback
            case nil: self = fallback
            }
        }
    }

    private static func css(_ value: String) -> ListMarker? {
        switch value {
        case "none": .hidden
        case "disc": .disc
        case "circle": .circle
        case "square": .square
        case "decimal", "decimal-leading-zero": .decimal
        case "lower-alpha", "lower-latin": .lowerAlpha
        case "upper-alpha", "upper-latin": .upperAlpha
        case "lower-roman": .lowerRoman
        case "upper-roman": .upperRoman
        default: nil
        }
    }

    func text(for number: Int) -> String? {
        switch self {
        case .hidden: nil
        case .disc: "•"
        case .circle: "◦"
        case .square: "▪"
        case .decimal: "\(number)."
        case .lowerAlpha: Self.alphabetic(number).map { $0 + "." } ?? "\(number)."
        case .upperAlpha: Self.alphabetic(number).map { $0.uppercased() + "." } ?? "\(number)."
        case .lowerRoman: Self.roman(number).map { $0.lowercased() + "." } ?? "\(number)."
        case .upperRoman: Self.roman(number).map { $0 + "." } ?? "\(number)."
        }
    }

    /// 1 → a, 26 → z, 27 → aa.
    private static func alphabetic(_ number: Int) -> String? {
        guard number > 0 else { return nil }
        var number = number, result = ""
        while number > 0 {
            number -= 1
            result = String(UnicodeScalar(UInt8(97 + number % 26))) + result
            number /= 26
        }
        return result
    }

    private static func roman(_ number: Int) -> String? {
        guard (1...3999).contains(number) else { return nil }
        let values = [(1000, "M"), (900, "CM"), (500, "D"), (400, "CD"), (100, "C"), (90, "XC"), (50, "L"), (40, "XL"),
                      (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")]
        var number = number, result = ""
        for (value, letters) in values {
            while number >= value { result += letters; number -= value }
        }
        return result
    }
}

/// The column spans of a table's rows, as kept in a `.table` style run: "1,1,1;3" is a row of three cells and a
/// row of one cell spanning three columns. Row n is the table's paragraph n and its cells are split by tabs.
struct TableShape: Equatable {
    var rows: [[Int]]

    init(rows: [[Int]]) { self.rows = rows }

    init(_ value: String?) {
        rows = (value ?? "").split(separator: ";", omittingEmptySubsequences: false).map { row in
            row.split(separator: ",").map { min(50, max(1, Int($0) ?? 1)) }
        }
    }

    var value: String { rows.map { $0.map(String.init).joined(separator: ",") }.joined(separator: ";") }

    /// The span of a cell, 1 when the shape doesn't say (a table split between two chapters loses its shape).
    func span(row: Int, cell: Int) -> Int {
        row < rows.count && cell < rows[row].count ? rows[row][cell] : 1
    }
}

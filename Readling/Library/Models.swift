import Foundation

struct ReadingPosition: Codable, Equatable, Sendable {
    var chapter: Int = 0
    /// UTF-16 offset in ReaderChapter.text (the same coordinate system as NSRange).
    var offset: Int = 0
    /// How far through the chapter the reader has seen, 0...1: the bottom of the last page or screen,
    /// where `offset` marks its top. Absent in positions saved before it was recorded.
    var fraction: Double?
}

/// A styled span of chapter text, in UTF-16 offsets.
struct TextStyleRun: Codable, Equatable, Sendable {
    enum Style: String, Codable, Sendable {
        // Inline.
        case italic, bold, sup, sub, code, strike
        /// A link; `value` is a web address or "path/inside/book.xhtml#id".
        case link
        /// One attachment character (U+FFFC); `value` names the stored image file and `alt` is its description.
        case image
        /// One attachment character drawn as a formula; `value` is its LaTeX and `alt` its text, for reading aloud and copying.
        case math
        /// One attachment character drawn as a horizontal rule (`hr`), alone in its paragraph.
        case rule
        // Paragraph-level: the style applies to every paragraph the run touches.
        /// A table: each paragraph is a row and tabs separate its cells. `value` gives each row's cells as their
        /// column spans, rows split by ";" and cells by ",", e.g. "1,1,1;3" (see `TableShape`).
        case table
        /// `value` is the level, "1" to "6"; absent for headings found in plain text.
        case heading
        case quote, list, center
    }
    var location: Int
    var length: Int
    var style: Style
    var value: String?
    var alt: String?
    var range: NSRange { NSRange(location: location, length: length) }
}

/// Chapter text is the single source of truth for rendering and for every
/// stored offset. Paragraphs end with "\n"; line breaks inside a paragraph
/// (verse, <br>) use U+2028 so they don't pick up paragraph spacing; an image
/// is one U+FFFC character.
struct ReaderChapter: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var text: String
    var styles: [TextStyleRun] = []
    /// The package path of the document this text came from. A long document is split
    /// into several chapters that share it; text imports have none.
    var source: String?
    /// Element ids and the offsets they point at, so links can jump inside the book.
    var anchors: [String: Int] = [:]

    private enum CodingKeys: String, CodingKey { case id, title, text, styles, source, anchors }
}

extension ReaderChapter {
    /// Chapters saved before links and images existed have no `source` or `anchors`.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        text = try container.decode(String.self, forKey: .text)
        // A run this version doesn't understand is dropped rather than failing the chapter.
        styles = try container.decodeIfPresent([Lossy<TextStyleRun>].self, forKey: .styles)?.compactMap(\.value) ?? []
        source = try container.decodeIfPresent(String.self, forKey: .source)
        anchors = try container.decodeIfPresent([String: Int].self, forKey: .anchors) ?? [:]
    }
}

/// Decodes an element of an array, or nothing when it can't: one unreadable entry doesn't fail the whole array.
struct Lossy<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

struct ChapterInfo: Codable, Equatable, Sendable {
    var title: String
    var length: Int
}

/// Library metadata. Chapter text lives in a separate per-book file
/// (see LibraryStore), so saving a position or a word never rewrites books.
struct ReaderBook: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var title: String
    var author: String
    var chapters: [ChapterInfo]
    var position: ReadingPosition = ReadingPosition()
    var isSample: Bool = false
    /// Width over height of the cover image saved beside the book's text; nil when the book has none.
    var coverAspectRatio: Double?
    /// True when the book was imported with everything needed to export it whole (see `BookPackage`).
    var hasPackage: Bool?
    /// File name of the reading text under `books/<id>/`; nil for the sample, whose text is built in. Rebuilt text
    /// goes to a new file, and the library switches to it in the same write that remaps offsets onto it.
    var contentFile: String?

    var progress: Double {
        guard !chapters.isEmpty else { return 0 }
        let chapter = min(max(position.chapter, 0), chapters.count - 1)
        let total = chapters.reduce(0) { $0 + $1.length }
        let before = chapters.prefix(chapter).reduce(0) { $0 + $1.length }
        // The offset is the top of the screen, so on the last page it alone never reaches the end.
        let seen = max(Double(position.offset), (position.fraction ?? 0) * Double(chapters[chapter].length))
        return min(1, (Double(before) + seen) / Double(max(total, 1)))
    }

    var canExport: Bool { hasPackage == true }
    /// Whether the text can be built again from the stored original.
    var canRebuild: Bool { hasPackage == true && !isSample }
    var isStarted: Bool { position.chapter > 0 || position.offset > 0 }
    var isFinished: Bool { progress >= 0.995 }
    var percentRead: Int { Int(progress * 100) }
    /// Width over height for laying out the cover; generated covers use 2:3.
    var coverAspect: Double { coverAspectRatio ?? 2 / 3 }
}

struct BookContent: Codable, Sendable {
    /// How the chapters are read.
    enum Format: String, Codable, Sendable {
        /// Text laid out by the app (TXT books, the sample, and EPUBs built before web reading): `text` is what is shown.
        case text
        /// Documents shown in a web view (EPUB): `text` is each document's text as `DocumentText` counts it.
        case web
    }

    var chapters: [ReaderChapter]
    var format: Format = .text

    init(chapters: [ReaderChapter], format: Format = .text) {
        self.chapters = chapters
        self.format = format
    }

    private enum CodingKeys: String, CodingKey { case chapters, format }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        chapters = try container.decode([ReaderChapter].self, forKey: .chapters)
        // Absent in text built before web reading; a format this version doesn't know reads as text it can't show well,
        // but data newer than the app never gets this far (docs/data-versioning.md 3.6).
        format = (try? container.decodeIfPresent(String.self, forKey: .format)).flatMap { $0.flatMap(Format.init(rawValue:)) } ?? .text
    }

    /// Where a link into the book lands: the chapter that holds the fragment, else the start of the document.
    func location(ofPath path: String, fragment: String?) -> (chapter: Int, offset: Int)? {
        var first: Int?
        for (index, chapter) in chapters.enumerated() where chapter.source == path {
            first = first ?? index
            if let fragment, let offset = chapter.anchors[fragment] { return (index, offset) }
        }
        return first.map { ($0, 0) }
    }

    var chapterInfo: [ChapterInfo] {
        chapters.map { ChapterInfo(title: $0.title, length: $0.text.utf16.count) }
    }
}

struct SavedPassage: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var bookID: UUID
    var bookTitle: String
    var chapterTitle: String
    var chapterIndex: Int
    var offset: Int
    var selection: String
    var sentence: String
    var mastered: Bool = false
    // Added in library version 2; optional so version 1 favorites still decode.
    var headword: String?
    var phonetic: String?
    var definition: String?
    var createdAt: Date?
    var reviewStage: Int?
    var dueAt: Date?
    /// Where `definition` came from when the dictionary had no entry, e.g. "机器翻译 · Apple 本机翻译".
    var definitionSource: String?

    var displayWord: String { headword ?? selection }
    var key: String { WordDictionary.normalize(headword ?? selection) }
    /// A saved sentence or longer expression rather than a word or set phrase.
    var isExpression: Bool { displayWord.split(whereSeparator: \.isWhitespace).count > 3 }

    func isDue(at date: Date) -> Bool { !mastered && (dueAt ?? .distantPast) <= date }
}

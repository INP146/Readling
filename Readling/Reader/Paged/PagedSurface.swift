import SwiftUI
import UIKit

/// Page-by-page reading. Each page lays out the text from where the page
/// before it ended in a page-sized container; what fits is the page, and that
/// same layout is what it shows, so pagination and display can't disagree.
/// Selections are reported in the same chapter coordinates as the scrolling
/// surface. The neighbouring chapters are laid out too, so turning across a
/// chapter boundary is an ordinary page turn.
@MainActor
struct PagedSurface: UIViewControllerRepresentable {
    var chapter: ReaderChapter
    /// Zero-based, for the "chapter n of m" footer.
    var chapterIndex: Int
    var chapterCount: Int
    /// Every chapter of the book, so a page's neighbours never depend on SwiftUI catching up after a chapter turn.
    var chapters: [ReaderChapter]
    var layout: ReaderLayout
    var palette: ReaderPalette
    var backdrop: ReaderBackdrop
    var backdropVersion: Int
    var turn: PageTurn
    var initialOffset: Int
    var jump: JumpRequest?
    /// Words still being learned; every occurrence gets a dotted underline.
    var learningForms: Set<String>
    /// True while the lookup card is up; the looked-up text stays selected until it closes, and like the toolbars,
    /// the card turns taps into closing it.
    var lookingUp: Bool
    /// False while the toolbars are up: taps only dismiss them, and words can't be looked up or selected.
    var interactive: Bool
    /// Seconds per page while auto reading.
    var autoTurnInterval: Double?
    var onPosition: (_ offset: Int, _ fraction: Double) -> Void
    var onTapBlank: () -> Void
    var onTurn: () -> Void
    /// The selection settled on a word or phrase; long press and double tap both select.
    var onLookup: (ReadingSelection) -> Void
    /// The selection went away.
    var onDeselect: () -> Void
    var onSave: (ReadingSelection) -> Void
    /// A page turn carried reading into another chapter, which this surface now shows.
    var onChapterTurn: (_ index: Int) -> Void
    /// Tried to turn past the first or last page of the book.
    var onBoundary: (_ forward: Bool) -> Void
    /// Where the book's image files are; without it pictures are left out.
    var resources: URL?
    /// A link was tapped; the argument is its target as stored in the chapter.
    var onTapLink: (String) -> Void = { _ in }

    func makeUIViewController(context: Context) -> PagerController { PagerController(self) }

    func updateUIViewController(_ controller: PagerController, context: Context) { controller.update(self) }

    static func dismantleUIViewController(_ controller: PagerController, coordinator: ()) { controller.stopAutoTurn() }
}

/// One chapter laid out page by page.
@MainActor
final class PagedChapter {
    let chapter: ReaderChapter
    let number: Int
    /// The chapter's text, shared by its pages for the sentences around selections.
    let text: NSString
    private(set) var layouts: [PageLayout] = []
    let wordRanges: [NSRange]
    let accent: UIColor
    var marked: [NSRange] = []
    var cache: [Int: PageController] = [:]

    var pages: [NSRange] { layouts.map(\.range) }

    init(_ chapter: ReaderChapter, number: Int, size: CGFloat, layout: ReaderLayout, ink: UIColor, accent: UIColor, pageSize: CGSize,
         forms: Set<String>, resources: URL?) {
        self.chapter = chapter
        self.number = number
        text = chapter.text as NSString
        self.accent = accent
        wordRanges = ReadingSurface.englishWordRanges(in: chapter.text)
        let full = NSTextStorage(attributedString: ReadingSurface.attributedText(for: chapter, size: size, layout: layout,
                                                                                             ink: ink, accent: accent, resources: resources,
                                                                                             width: pageSize.width))
        marked = ReaderTextTools.markedRanges(in: chapter.text, words: wordRanges, forms: forms)
        ReaderTextTools.applyMarks(marked, replacing: [], color: accent, in: full)
        // Each page is handed some text past what it can hold; a generous first guess saves laying out twice.
        let guess = max(500, Int(pageSize.width * pageSize.height / (size * size * 0.25)))
        var start = 0
        repeat {
            let page = PageLayout(text: full, from: start, guess: guess, size: pageSize)
            // A line taller than the page can never be placed; stop rather than loop.
            guard page.range.length > 0 || layouts.isEmpty else { break }
            layouts.append(page)
            start = NSMaxRange(page.range)
        } while start < full.length
    }

    func applyMarks(_ forms: Set<String>) {
        let ranges = ReaderTextTools.markedRanges(in: chapter.text, words: wordRanges, forms: forms)
        guard ranges != marked else { return }
        for page in layouts { page.applyMarks(ranges, replacing: marked, color: accent) }
        marked = ranges
    }

    func pageIndex(containing offset: Int) -> Int {
        pages.firstIndex { offset < NSMaxRange($0) } ?? max(0, pages.count - 1)
    }
}

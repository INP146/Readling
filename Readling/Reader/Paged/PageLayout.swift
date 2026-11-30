import SwiftUI
import UIKit

/// One page's text, laid out alone in a page-sized container: what fits is the page. It holds some text past the page
/// so the last line breaks as it would in the whole chapter; the container just never shows it.
@MainActor
final class PageLayout {
    /// The page's part of the chapter.
    let range: NSRange
    let container: NSTextContainer
    /// Containers don't keep their layout manager or its storage.
    private let storage: NSTextStorage

    init(text: NSAttributedString, from start: Int, guess: Int, size: CGSize) {
        let string = text.string as NSString
        var length = guess
        while true {
            // End the excerpt at a space, so no word is cut short where a line might break.
            var end = min(string.length, start + length)
            if end < string.length {
                let space = string.rangeOfCharacter(from: .whitespacesAndNewlines, range: NSRange(location: end, length: string.length - end))
                end = space.location == NSNotFound ? string.length : space.location
            }
            let storage = NSTextStorage(attributedString: text.attributedSubstring(from: NSRange(location: start, length: end - start)))
            let manager = NSLayoutManager()
            storage.addLayoutManager(manager)
            let container = NSTextContainer(size: size)
            container.lineFragmentPadding = 0
            manager.addTextContainer(container)
            let fits = manager.characterRange(forGlyphRange: manager.glyphRange(for: container), actualGlyphRange: nil).length
            // Filling the whole excerpt means more might have fitted, unless it ran to the end of the chapter.
            if fits < storage.length || end == string.length {
                range = NSRange(location: start, length: fits)
                self.container = container
                self.storage = storage
                return
            }
            length *= 2
        }
    }

    /// The part of a chapter range on this page, in the page's own text; nil when none of it is.
    func local(_ range: NSRange) -> NSRange? {
        let part = NSIntersectionRange(range, self.range)
        return part.length > 0 ? NSRange(location: part.location - self.range.location, length: part.length) : nil
    }

    func applyMarks(_ ranges: [NSRange], replacing old: [NSRange], color: UIColor) {
        // The text held past the page too, should it ever be laid out.
        let held = NSRange(location: range.location, length: storage.length)
        func local(_ range: NSRange) -> NSRange? {
            let part = NSIntersectionRange(range, held)
            return part.length > 0 ? NSRange(location: part.location - held.location, length: part.length) : nil
        }
        ReaderTextTools.applyMarks(ranges.compactMap(local), replacing: old.compactMap(local), color: color, in: storage)
    }
}

/// Shows one page's own layout. UIKit lets only the first text container of a layout manager be selected, which is
/// why every page has a layout of its own.
final class PageTextView: UITextView {
    let page: PageLayout
    /// The whole chapter, so a selection's sentence can run on across pages.
    let chapterText: NSString

    @MainActor
    init(page: PageLayout, chapterText: NSString, frame: CGRect) {
        self.page = page
        self.chapterText = chapterText
        super.init(frame: frame, textContainer: page.container)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        ReaderTextTools.tightSelectionRects(super.selectionRects(for: range), in: self)
    }

    override func caretRect(for position: UITextPosition) -> CGRect {
        ReaderTextTools.tightRect(super.caretRect(for: position), in: self)
    }
}

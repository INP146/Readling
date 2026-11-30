import SwiftUI
import UIKit

extension ReadingSurface {
    /// The chapter's text view with the neighbouring chapters a screen above and below it. Past the text's ends a drag
    /// moves the whole stage instead of the text, so the chapters scroll on into each other. The text view's own
    /// insets stay as they are: text selection reads them as what is in view, and with room for a neighbour in them
    /// a long press scrolled away on its own.
    final class ReadingStage: UIView {
        let textView = ReaderTextView.make()
        /// How far the stage has moved: toward the next chapter when positive, toward the previous when negative.
        var shift: CGFloat = 0 {
            didSet { if shift != oldValue { place() } }
        }
        var following: ReaderTextView? {
            didSet { replace(oldValue, with: following) }
        }
        var preceding: ReaderTextView? {
            didSet { replace(oldValue, with: preceding) }
        }
        /// The size changed; neighbours were laid out for the old one.
        var sizeChanged: (() -> Void)?
        private var placedSize: CGSize = .zero

        override init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
            addSubview(textView)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            let changed = bounds.size != placedSize
            placedSize = bounds.size
            place()
            if changed { sizeChanged?() }
        }

        private func replace(_ old: ReaderTextView?, with new: ReaderTextView?) {
            guard old !== new else { return }
            old?.removeFromSuperview()
            if let new { insertSubview(new, belowSubview: textView) }
            place()
        }

        private func place() {
            let size = bounds.size
            textView.frame = CGRect(origin: CGPoint(x: 0, y: -shift), size: size)
            following?.frame = CGRect(origin: CGPoint(x: 0, y: size.height - shift), size: size)
            preceding?.frame = CGRect(origin: CGPoint(x: 0, y: -size.height - shift), size: size)
        }
    }

    final class ReaderTextView: UITextView {
        /// The window's safe area at the top and bottom: the text is read between them.
        private(set) var windowInsets: UIEdgeInsets = .zero
        var didLayout: (() -> Void)?
        var willChangeWidth: (() -> Void)?
        /// The width changed, including the first time it is known; called before the text is laid out at it.
        var widthChanged: (() -> Void)?
        private var laidOutWidth: CGFloat = 0

        override func layoutSubviews() {
            if laidOutWidth > 0, abs(bounds.width - laidOutWidth) > 0.5 { willChangeWidth?() }
            let changed = abs(bounds.width - laidOutWidth) > 0.5
            laidOutWidth = bounds.width
            if changed { widthChanged?() }
            updateWindowInsets()
            super.layoutSubviews()
            didLayout?()
        }

        override func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
            ReaderTextTools.tightSelectionRects(super.selectionRects(for: range), in: self)
        }

        override func caretRect(for position: UITextPosition) -> CGRect {
            ReaderTextTools.tightRect(super.caretRect(for: position), in: self)
        }

        /// A text view set up the way the reader shows a chapter; previews of neighbouring chapters use it too,
        /// so what they show is what the chapter shows once open.
        static func make() -> ReaderTextView {
            // TextKit 1 gives reliable character/glyph anchors and temporary attributes.
            let view = ReaderTextView(usingTextLayoutManager: false)
            view.isEditable = false
            view.showsHorizontalScrollIndicator = false
            view.backgroundColor = .clear // The backdrop behind shows paper and texture.
            view.tintColor = .readerAccent
            view.textContainer.lineFragmentPadding = 0
            // Insets follow the window, not the bars, so showing/hiding chrome never moves the text.
            view.contentInsetAdjustmentBehavior = .never
            view.dataDetectorTypes = []
            return view
        }

        var minimumY: CGFloat { -windowInsets.top }

        var maximumY: CGFloat { max(minimumY, contentSize.height - bounds.height + windowInsets.bottom) }

        /// Where the view scrolls to show `offset`: its line a little below the top, within the text's ends.
        func anchoredY(at offset: Int) -> CGFloat? {
            let length = textStorage.length
            guard length > 0 else { return nil }
            let offset = min(max(0, offset), length - 1)
            layoutManager.ensureLayout(for: textContainer) // Chapters are bounded by ChapterLayout.maximumLength.
            let glyph = layoutManager.glyphIndexForCharacter(at: offset)
            let rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let y = rect.minY + textContainerInset.top - windowInsets.top - 16
            return min(maximumY, max(minimumY, y))
        }

        private func updateWindowInsets() {
            guard let window else { return }
            let insets = UIEdgeInsets(top: window.safeAreaInsets.top, left: 0, bottom: window.safeAreaInsets.bottom, right: 0)
            guard insets != windowInsets else { return }
            let shift = insets.top - windowInsets.top
            windowInsets = insets
            contentInset = insets
            verticalScrollIndicatorInsets = insets
            contentOffset.y -= shift
        }
    }
}

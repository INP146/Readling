import SwiftUI
import UIKit

extension ReadingSurface {
    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        private var parent: ReadingSurface
        private weak var textView: ReaderTextView?
        private weak var stage: ReadingStage?
        private var renderedChapterID: String?
        private var renderedStyle: (size: CGFloat, layout: ReaderLayout, palette: ReaderPalette)?
        /// The text width tables were laid out for; nil when the chapter has none, since then the width doesn't matter.
        private var renderedTableWidth: CGFloat?
        private var wordRanges: [NSRange] = []
        private var marked: [NSRange] = []
        private var pendingAnchor: Int?
        private var pendingHighlight: Int?
        private var lastVisibleOffset = 0
        private var lastReported: (offset: Int, fraction: Double)?
        private var lastJumpID: UUID?
        private var restoring = false
        private var positionScheduled = false
        private var tapFilter = TapFilter()
        private let blankTap = DeferredTap()
        private let selectionLookup = SelectionLookup()
        private let flash = WordFlash()
        private var displayLink: CADisplayLink?
        private var lastTick: CFTimeInterval?
        private var autoScrollCarry: CGFloat = 0
        private var reachedEnd = false
        private var previewsScheduled = false
        /// Where the pan's translation stood when the text reached the end being pulled past, and which end.
        private var pull: (translation: CGFloat, forward: Bool)?
        private var settling = false
        private var spring: Spring?
        private var springLink: CADisplayLink?
        /// Which neighbour letting go now would turn to: true for the next chapter, false for the previous one.
        private var armed: Bool?
        private let armFeedback = UIImpactFeedbackGenerator(style: .medium)

        init(_ parent: ReadingSurface) { self.parent = parent }

        func attach(to stage: ReadingStage) {
            let view = stage.textView
            self.stage = stage
            textView = view
            stage.sizeChanged = { [weak self, weak stage] in
                guard let self, let stage, self.stage === stage else { return }
                self.dropPreviews()
                self.placeNeighbours()
            }
            view.didLayout = { [weak self, weak view] in
                guard let self, let view, self.textView === view else { return }
                self.finishLayout()
            }
            view.willChangeWidth = { [weak self, weak view] in
                guard let self, let view, self.textView === view, self.pendingAnchor == nil else { return }
                self.pendingAnchor = self.lastVisibleOffset
            }
            view.widthChanged = { [weak self, weak view] in
                guard let self, let view, self.textView === view, let rendered = self.renderedTableWidth,
                      abs(self.textWidth(in: view) - rendered) > 0.5 else { return }
                self.render(in: view)
            }
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            view.addGestureRecognizer(tap)
            selectionLookup.look = { [weak self] value, _ in self?.parent.onLookup(value) }
            selectionLookup.clear = { [weak self] in self?.parent.onDeselect() }
            view.addGestureRecognizer(selectionLookup.fingers)
            view.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: "选择下一个单词", target: self, selector: #selector(selectNextWord)),
                UIAccessibilityCustomAction(name: "选择上一个单词", target: self, selector: #selector(selectPreviousWord)),
                UIAccessibilityCustomAction(name: "查词", target: self, selector: #selector(accessibleLookup)),
                UIAccessibilityCustomAction(name: "收藏", target: self, selector: #selector(accessibleSave)),
                UIAccessibilityCustomAction(name: "下一章", target: self, selector: #selector(accessibleNextChapter)),
                UIAccessibilityCustomAction(name: "上一章", target: self, selector: #selector(accessiblePreviousChapter))
            ]
        }

        func detach(from stage: ReadingStage) {
            let view = stage.textView
            guard textView === view else { return } // A superseded view must not clear the current one.
            stage.sizeChanged = nil
            flash.cancel()
            blankTap.cancel()
            selectionLookup.cancel()
            view.removeGestureRecognizer(selectionLookup.fingers)
            dropPreviews()
            stopSpring()
            stopAutoScroll()
            view.delegate = nil
            view.didLayout = nil
            view.willChangeWidth = nil
            view.widthChanged = nil
            textView = nil
            self.stage = nil
        }

        func update(_ value: ReadingSurface, in view: ReaderTextView) {
            if parent.lookingUp && !value.lookingUp { selectionLookup.cardClosed() }
            if parent.previousChapter?.id != value.previousChapter?.id || parent.nextChapter?.id != value.nextChapter?.id
                || parent.learningForms != value.learningForms || parent.resources != value.resources {
                dropPreviews()
            }
            parent = value // Refresh callbacks even when the document is unchanged.
            let size = ReaderTypography.pointSize(value.layout.fontSize)
            let chapterChanged = renderedChapterID != value.chapter.id
            let styleChanged = renderedStyle.map { $0.size != size || $0.layout != value.layout || $0.palette != value.palette } ?? true
            if chapterChanged || styleChanged {
                let anchor = pendingAnchor ?? (chapterChanged ? value.initialOffset : visibleOffset(in: view))
                let margin = value.layout.margin
                view.textContainerInset = UIEdgeInsets(top: 24, left: margin, bottom: 96, right: margin)
                render(in: view)
                view.tintColor = value.palette.accent
                if chapterChanged {
                    wordRanges = ReadingSurface.englishWordRanges(in: value.chapter.text)
                    lastReported = nil
                    lastVisibleOffset = max(0, value.initialOffset)
                }
                renderedChapterID = value.chapter.id
                renderedStyle = (size, value.layout, value.palette)
                pendingAnchor = anchor
                view.setNeedsLayout()
            }
            if marked != value.markedRanges {
                ReaderTextTools.applyMarks(value.markedRanges, replacing: marked, color: value.palette.accent, in: view.textStorage)
                marked = value.markedRanges
            }
            if let jump = value.jump, jump.id != lastJumpID {
                lastJumpID = jump.id
                pendingAnchor = jump.offset
                pendingHighlight = jump.highlight ? jump.offset : nil
                view.setNeedsLayout()
            }
            if view.isSelectable != value.interactive { view.isSelectable = value.interactive }
            if value.autoScrollSpeed != nil { startAutoScroll() } else { stopAutoScroll() }
        }

        /// Sets the chapter's text for the current settings and width, then puts the saved-word marks back.
        private func render(in view: ReaderTextView) {
            let value = parent
            let hasTables = value.chapter.styles.contains { $0.style == .table }
            let width = textWidth(in: view)
            view.attributedText = ReadingSurface.attributedText(for: value.chapter, size: ReaderTypography.pointSize(value.layout.fontSize),
                                                                layout: value.layout, ink: value.palette.ink, accent: value.palette.accent,
                                                                resources: value.resources, width: width > 1 ? width : nil)
            renderedTableWidth = hasTables ? width : nil
            dropPreviews() // They were laid out for the old settings or width.
            marked = []
            flash.forget()
            if !value.markedRanges.isEmpty {
                ReaderTextTools.applyMarks(value.markedRanges, replacing: [], color: value.palette.accent, in: view.textStorage)
                marked = value.markedRanges
            }
        }

        private func textWidth(in view: ReaderTextView) -> CGFloat {
            view.bounds.width - view.textContainerInset.left - view.textContainerInset.right
        }

        // MARK: Layout and position

        private func finishLayout() {
            guard !restoring, let view = textView, view.bounds.width > 1, view.bounds.height > 1 else { return }
            if let anchor = pendingAnchor {
                restoring = true
                pendingAnchor = nil
                let length = view.textStorage.length
                if let y = view.anchoredY(at: anchor) {
                    view.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                }
                restoring = false
                if let offset = pendingHighlight {
                    pendingHighlight = nil
                    let range = ReaderTextTools.wordRange(containing: offset, in: wordRanges)
                        ?? NSRange(location: min(offset, max(0, length - 1)), length: length > 0 ? 1 : 0)
                    flash.show(range, in: view.textStorage)
                }
            }
            placeNeighbours()
            schedulePositionReport()
        }

        private func minimumY(in view: ReaderTextView) -> CGFloat { view.minimumY }

        private func maximumY(in view: ReaderTextView) -> CGFloat { view.maximumY }

        private func visibleOffset(in view: ReaderTextView) -> Int {
            guard view.textStorage.length > 0, view.bounds.width > 1 else { return 0 }
            let manager = view.layoutManager
            let y = max(0, view.contentOffset.y + view.windowInsets.top + 16 - view.textContainerInset.top)
            let glyph = manager.glyphIndex(for: CGPoint(x: 0, y: y), in: view.textContainer)
            guard glyph < manager.numberOfGlyphs else { return max(0, view.textStorage.length - 1) }
            var line = NSRange()
            _ = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &line)
            return manager.characterIndexForGlyph(at: line.location)
        }

        private func fraction(in view: ReaderTextView) -> Double {
            let scrollable = view.maximumY - view.minimumY
            guard scrollable > 1 else { return 1 }
            return min(1, max(0, (view.contentOffset.y - view.minimumY) / scrollable))
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let view = textView else { return }
            followPull(in: view)
            guard !restoring, pendingAnchor == nil else { return }
            placeNeighbours()
            lastVisibleOffset = visibleOffset(in: view)
            schedulePositionReport()
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            selectionLookup.dismiss()
            pull = nil
            armed = nil
            armFeedback.prepare()
            parent.onScroll()
        }

        func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                       targetContentOffset: UnsafeMutablePointer<CGPoint>) {
            pull = nil
            guard let stage, let view = textView, stage.shift != 0 else { return }
            // The text stays at its end; the stage springs on to the neighbour or back.
            targetContentOffset.pointee.y = min(view.maximumY, max(view.minimumY, view.contentOffset.y))
            let turn = armed
            armed = nil
            let height = stage.bounds.height
            if stage.shift > 0 {
                settle(to: turn == true ? height : 0, velocity: velocity.y, turning: turn == true ? true : nil)
            } else {
                settle(to: turn == false ? -height : 0, velocity: velocity.y, turning: turn == false ? false : nil)
            }
        }

        // MARK: Neighbouring chapters

        /// How far into a neighbouring chapter the reader pulls before letting go turns to it.
        private static let turnThreshold: CGFloat = 0

        /// While a finger pulls past an end of the text, holds the text there and moves the stage with the finger instead.
        private func followPull(in view: ReaderTextView) {
            guard let stage, !settling, [.began, .changed].contains(view.panGestureRecognizer.state) else { return }
            let translation = view.panGestureRecognizer.translation(in: stage).y
            let y = view.contentOffset.y
            if pull == nil {
                // The finger has already gone this far past the end.
                if stage.following != nil, y > view.maximumY + 0.5 {
                    pull = (translation + (y - view.maximumY), true)
                } else if stage.preceding != nil, y < view.minimumY - 0.5 {
                    pull = (translation - (view.minimumY - y), false)
                } else {
                    return
                }
            }
            guard let pull else { return }
            let shift = pull.forward ? max(0, pull.translation - translation) : min(0, pull.translation - translation)
            stage.shift = shift
            if shift == 0 {
                self.pull = nil // Back within the text, which scrolls as usual again.
            } else {
                let end = pull.forward ? view.maximumY : view.minimumY
                if abs(view.contentOffset.y - end) > 0.01 { view.contentOffset.y = end }
            }
            let now: Bool? = abs(shift) >= Self.turnThreshold ? pull.forward : nil
            guard now != armed else { return }
            armed = now
            if now != nil {
                armFeedback.impactOccurred()
                armFeedback.prepare()
            }
        }

        /// Springs the stage to `target` from the speed the finger let go at, then opens the neighbour it came to rest on.
        /// It moves frame by frame rather than in a UIView animation: that sets the end frames at once, and the text view
        /// leaving the screen, placed outside the stage from the start, stopped drawing while it still showed.
        private func settle(to target: CGFloat, velocity: CGFloat, turning: Bool?) {
            guard let stage else { return }
            guard abs(target - stage.shift) > 0.5 else {
                stage.shift = target
                if let turning { parent.onTurnChapter(turning) }
                return
            }
            settling = true
            stage.isUserInteractionEnabled = false // A touch mid-spring would land on where things are headed.
            // The velocity is in points per millisecond, and positive toward the next chapter like the shift.
            spring = Spring(from: stage.shift, to: target, velocity: velocity * 1000, turning: turning)
            if springLink == nil {
                let link = CADisplayLink(target: self, selector: #selector(springTick(_:)))
                link.add(to: .main, forMode: .common)
                springLink = link
            }
        }

        @objc private func springTick(_ link: CADisplayLink) {
            guard let stage, var spring else { stopSpring(); return }
            if spring.start == nil { spring.start = link.timestamp }
            let elapsed = link.targetTimestamp - (spring.start ?? link.timestamp)
            let (position, done) = spring.position(at: elapsed)
            self.spring = spring
            stage.shift = position
            guard done else { return }
            stopSpring()
            stage.isUserInteractionEnabled = true
            settling = false
            if let turning = spring.turning { parent.onTurnChapter(turning) }
        }

        private func stopSpring() {
            springLink?.invalidate()
            springLink = nil
            spring = nil
        }

        /// A critically damped spring: comes to rest without overshooting, starting at the finger's speed.
        private struct Spring {
            let from: CGFloat
            let to: CGFloat
            let velocity: CGFloat
            let turning: Bool?
            var start: CFTimeInterval?
            /// Stiffness; at this the stage settles in about 0.4 s.
            private let omega: CGFloat = 13

            init(from: CGFloat, to: CGFloat, velocity: CGFloat, turning: Bool?) {
                self.from = from
                self.to = to
                self.velocity = velocity
                self.turning = turning
            }

            func position(at time: CFTimeInterval) -> (CGFloat, done: Bool) {
                let t = CGFloat(max(0, time))
                let c1 = from - to
                let c2 = velocity + omega * c1
                let decay = exp(-omega * t)
                let offset = (c1 + c2 * t) * decay
                let speed = (c2 - omega * (c1 + c2 * t)) * decay
                // Never past the end it is headed for, so the leaving chapter doesn't peek back.
                let clamped = from < to ? min(to, to + offset) : max(to, to + offset)
                let done = (abs(offset) < 0.5 && abs(speed) < 20) || t > 1.5
                return (done ? to : clamped, done)
            }
        }

        /// Builds the neighbours the stage is missing, a moment after this chapter shows.
        private func placeNeighbours() {
            guard let stage, stage.bounds.width > 1, stage.bounds.height > 1 else { return }
            let wanted = (parent.nextChapter != nil && stage.following == nil) || (parent.previousChapter != nil && stage.preceding == nil)
            guard wanted, !previewsScheduled else { return }
            previewsScheduled = true
            // Laying out a chapter takes a moment; let this one show first.
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.previewsScheduled = false
                guard let stage = self.stage, let view = self.textView, stage.bounds.width > 1 else { return }
                if stage.following == nil, let next = self.parent.nextChapter {
                    stage.following = self.makePreview(of: next, atEnd: false, in: view)
                }
                if stage.preceding == nil, let previous = self.parent.previousChapter {
                    stage.preceding = self.makePreview(of: previous, atEnd: true, in: view)
                }
            }
        }

        private func makePreview(of chapter: ReaderChapter, atEnd: Bool, in view: ReaderTextView) -> ReaderTextView {
            let value = parent
            let preview = ReaderTextView.make()
            preview.isSelectable = false
            preview.isUserInteractionEnabled = false
            preview.showsVerticalScrollIndicator = false
            preview.accessibilityElementsHidden = true
            preview.textContainerInset = view.textContainerInset
            preview.frame = CGRect(origin: .zero, size: view.bounds.size)
            let width = textWidth(in: view)
            preview.attributedText = ReadingSurface.attributedText(
                for: chapter, size: ReaderTypography.pointSize(value.layout.fontSize), layout: value.layout,
                ink: value.palette.ink, accent: value.palette.accent, resources: value.resources, width: width > 1 ? width : nil)
            if !value.learningForms.isEmpty {
                let marks = ReaderTextTools.markedRanges(in: chapter.text, words: ReadingSurface.englishWordRanges(in: chapter.text),
                                                         forms: value.learningForms)
                ReaderTextTools.applyMarks(marks, replacing: [], color: value.palette.accent, in: preview.textStorage)
            }
            // Where the chapter will be scrolled once it opens, worked out the same way it is then.
            let anchor = atEnd ? chapter.text.utf16.count - 1 : 0
            preview.didLayout = { [weak preview] in
                guard let preview, preview.bounds.height > 1, let y = preview.anchoredY(at: anchor),
                      abs(preview.contentOffset.y - y) > 0.5 else { return }
                preview.contentOffset.y = y
            }
            return preview
        }

        private func dropPreviews() {
            stage?.following = nil
            stage?.preceding = nil
            if !settling { stage?.shift = 0 }
            pull = nil
            armed = nil
        }

        private func schedulePositionReport() {
            guard !positionScheduled else { return }
            positionScheduled = true
            // Coalesce scrolling and never change SwiftUI state inside updateUIView.
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.positionScheduled = false
                guard self.pendingAnchor == nil, let view = self.textView else { return }
                let offset = self.visibleOffset(in: view)
                let fraction = (self.fraction(in: view) * 100).rounded() / 100
                self.lastVisibleOffset = offset
                guard self.lastReported?.offset != offset || self.lastReported?.fraction != fraction else { return }
                self.lastReported = (offset, fraction)
                self.parent.onPosition(offset, fraction)
            }
        }

        // MARK: Auto reading

        private func startAutoScroll() {
            guard displayLink == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
            lastTick = nil
            reachedEnd = false
        }

        private func stopAutoScroll() {
            displayLink?.invalidate()
            displayLink = nil
        }

        @objc private func tick(_ link: CADisplayLink) {
            defer { lastTick = link.timestamp }
            guard let view = textView, let speed = parent.autoScrollSpeed, let last = lastTick,
                  !view.isDragging, !view.isDecelerating, pendingAnchor == nil else { return }
            // Whole pixels only, so text never renders between pixel rows.
            let scale = view.traitCollection.displayScale
            autoScrollCarry += CGFloat(speed * (link.timestamp - last)) * scale
            let step = autoScrollCarry.rounded(.down)
            guard step >= 1 else { return }
            autoScrollCarry -= step
            let limit = maximumY(in: view)
            if view.contentOffset.y >= limit - 0.5 {
                // With the next chapter below, reading runs on until it fills the screen, then it opens.
                if let stage, stage.following != nil, stage.shift < stage.bounds.height {
                    stage.shift = min(stage.bounds.height, stage.shift + step / scale)
                    return
                }
                guard !reachedEnd else { return }
                reachedEnd = true
                parent.onReachEnd()
                return
            }
            view.contentOffset.y = min(limit, view.contentOffset.y + step / scale)
        }

        // MARK: Tapping

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let view = textView else { return false }
            tapFilter.began(touch, in: view)
            blankTap.touchBegan()
            // A tap that stops a fling only stops it.
            return !view.isDragging && !view.isDecelerating && !UIAccessibility.isVoiceOverRunning
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true // UITextView's own selection recognizers keep working.
        }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let view = textView, tapFilter.isQuick else { return }
            // Like the toolbars, the card (or a selection on its way to one) masks the page: a tap only closes it.
            if tapFilter.beganWithSelection || parent.lookingUp {
                selectionLookup.deselect()
                parent.onDeselect()
                return
            }
            guard view.selectedRange.length == 0 else { return } // The second tap of a double tap selected a word.
            guard parent.interactive else { parent.onTapBlank(); return }
            let location = gesture.location(in: view)
            if let target = ReaderTextTools.link(at: location, in: view) {
                parent.onTapLink(target)
            } else {
                blankTap.run { [weak self, weak view] in
                    guard let self, let view, view.selectedRange.length == 0 else { return }
                    self.parent.onTapBlank()
                }
            }
        }

        // Selecting is looking up: long press or double tap a word, drag the handles to widen it to a phrase.
        func textViewDidChangeSelection(_ textView: UITextView) {
            selectionLookup.changed(in: textView)
        }

        // The lookup card offers what the edit menu would.
        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            ReaderTextTools.noEditMenu
        }

        // MARK: Accessibility

        private func accessibleSelection() -> ReadingSelection? {
            guard let view = textView else { return nil }
            if view.selectedRange.length > 0 { return ReaderTextTools.selection(for: view.selectedRange, in: view) }
            let offset = visibleOffset(in: view)
            guard let range = ReaderTextTools.wordRange(containing: offset, in: wordRanges)
                    ?? wordRanges.first(where: { $0.location >= offset }) else { return nil }
            return ReaderTextTools.selection(for: range, in: view)
        }

        @objc private func accessibleLookup() -> Bool {
            guard let value = accessibleSelection() else { return false }
            parent.onLookup(value)
            return true
        }

        @objc private func accessibleNextChapter() -> Bool {
            guard parent.nextChapter != nil else { return false }
            parent.onTurnChapter(true)
            return true
        }

        @objc private func accessiblePreviousChapter() -> Bool {
            guard parent.previousChapter != nil else { return false }
            parent.onTurnChapter(false)
            return true
        }

        @objc private func accessibleSave() -> Bool {
            guard let value = accessibleSelection() else { return false }
            parent.onSave(value)
            return true
        }

        @objc private func selectNextWord() -> Bool { moveAccessibleSelection(forward: true) }
        @objc private func selectPreviousWord() -> Bool { moveAccessibleSelection(forward: false) }

        private func moveAccessibleSelection(forward: Bool) -> Bool {
            guard let view = textView else { return false }
            let selected = view.selectedRange
            let start = selected.length > 0 ? selected.location : visibleOffset(in: view)
            let range = forward
                ? wordRanges.first { $0.location >= (selected.length > 0 ? NSMaxRange(selected) : start) }
                : wordRanges.last { $0.location < start }
            guard let range, let value = ReaderTextTools.selection(for: range, in: view) else { return false }
            view.selectedRange = range
            view.scrollRangeToVisible(range)
            UIAccessibility.post(notification: .announcement, argument: value.text)
            return true
        }
    }
}

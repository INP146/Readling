import SwiftUI
import UIKit

/// Text pages: each one laid out alone (`PagedChapter`), turned by `PageTurningController`.
final class PagerController: PageTurningController, UITextViewDelegate, UIGestureRecognizerDelegate {
    private var config: PagedSurface
    /// Chapters laid out so far, by number: the one being read and its neighbours.
    private var laidOut: [Int: PagedChapter] = [:]
    /// The chapter of the page on screen.
    private var book: PagedChapter?
    private var current = 0
    private var renderedKey: RenderKey?
    private var anchor: Int
    private var pendingJump: JumpRequest?
    private var lastJumpID: UUID?
    private var lastReported: Int?
    private var tapFilter = TapFilter()
    private let blankTap = DeferredTap()
    private let selectionLookup = SelectionLookup()
    private let flash = WordFlash()
    private var autoTurn: (interval: Double, task: Task<Void, Never>)?

    private struct RenderKey: Equatable {
        var chapterID: String
        var size: CGFloat
        var layout: ReaderLayout
        var palette: ReaderPalette
        var bounds: CGSize
        var insets: UIEdgeInsets
    }

    init(_ config: PagedSurface) {
        self.config = config
        anchor = max(0, config.initialOffset)
        super.init(turnStyle: config.turn)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = config.palette.paper
        view.accessibilityIdentifier = "reading-pages"
        setUpTurning()
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
        selectionLookup.look = { [weak self] value, text in
            guard let self else { return }
            // A page turned away meanwhile keeps no selection behind.
            guard text === self.currentTextView, !self.pagerBusy() else { self.selectionLookup.dismiss(); return }
            self.config.onLookup(value)
        }
        selectionLookup.clear = { [weak self] in self?.config.onDeselect() }
        view.addGestureRecognizer(selectionLookup.fingers)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        renderIfNeeded()
    }

    func update(_ value: PagedSurface) {
        let old = config
        config = value
        if old.lookingUp && !value.lookingUp { selectionLookup.cardClosed() }
        if old.backdrop != value.backdrop || old.backdropVersion != value.backdropVersion {
            for page in laidOut.values.flatMap(\.cache.values) { page.backdrop.backdrop = value.backdrop; page.backdrop.refresh() }
        }
        if old.interactive != value.interactive {
            for page in laidOut.values.flatMap(\.cache.values) { page.textView?.isSelectable = value.interactive }
        }
        if let jump = value.jump, jump.id != lastJumpID {
            lastJumpID = jump.id
            pendingJump = jump
            cancelQueuedTurns()
        }
        renderIfNeeded()
        if old.learningForms != value.learningForms { laidOut.values.forEach { $0.applyMarks(value.learningForms) } }
        if let jump = pendingJump, let book {
            pendingJump = nil
            show(book.pageIndex(containing: jump.offset), of: book, forward: true, animated: false)
            if jump.highlight, let text = currentTextView as? PageTextView {
                let range = ReaderTextTools.wordRange(containing: jump.offset, in: book.wordRanges) ?? NSRange(location: jump.offset, length: 1)
                if let local = text.page.local(range) { flash.show(local, in: text.textStorage) }
            }
        }
        if value.autoTurnInterval != autoTurn?.interval { restartAutoTurn() }
    }

    // MARK: Pagination

    private var safeInsets: UIEdgeInsets { view.window?.safeAreaInsets ?? view.safeAreaInsets }

    /// Blank space under the footer labels.
    private var footerBottomSpace: CGFloat { max(safeInsets.bottom, 12) + 4 }

    /// Text keeps at least one line of 20 pt body text clear above the footer.
    private var footerGap: CGFloat {
        ReaderTypography.font(config.layout.typeface, size: 20).lineHeight * CGFloat(config.layout.lineSpacing)
    }

    /// Where text sits on every page; the header and footer use the bands outside it.
    fileprivate var textFrame: CGRect {
        let insets = safeInsets
        let margin = CGFloat(config.layout.margin)
        return CGRect(x: insets.left + margin, y: insets.top + 34,
                      width: max(1, view.bounds.width - insets.left - insets.right - margin * 2),
                      height: max(1, view.bounds.height - insets.top - 34 - footerBottomSpace - 16 - footerGap))
    }

    /// The page number and chapter progress, pinned above the bottom blank.
    fileprivate var footerFrame: CGRect {
        let text = textFrame
        return CGRect(x: text.minX, y: view.bounds.height - footerBottomSpace - 16, width: text.width, height: 16)
    }

    private func renderKey(for chapterID: String) -> RenderKey {
        RenderKey(chapterID: chapterID, size: ReaderTypography.pointSize(config.layout.fontSize), layout: config.layout,
                  palette: config.palette, bounds: view.bounds.size, insets: safeInsets)
    }

    private func renderIfNeeded() {
        guard isViewLoaded, view.bounds.width > 1, view.bounds.height > 1, view.window != nil else { return }
        let key = renderKey(for: config.chapter.id)
        guard key != renderedKey else { return }
        if let book, book.chapter.id == config.chapter.id, book.pages.indices.contains(current) {
            anchor = book.pages[current].location
        } else if renderedKey != nil {
            anchor = max(0, config.initialOffset) // Opened another chapter.
        }
        renderedKey = key
        view.backgroundColor = config.palette.paper
        flash.cancel()
        let book = makeLayout(for: config.chapter, number: config.chapterIndex)
        laidOut = [book.number: book]
        self.book = book
        current = -1
        lastReported = nil
        cancelQueuedTurns()
        show(book.pageIndex(containing: anchor), of: book, forward: true, animated: false)
    }

    private func makeLayout(for chapter: ReaderChapter, number: Int) -> PagedChapter {
        PagedChapter(chapter, number: number, size: ReaderTypography.pointSize(config.layout.fontSize), layout: config.layout,
                     ink: config.palette.ink, accent: config.palette.accent, pageSize: textFrame.size, forms: config.learningForms, resources: config.resources)
    }

    /// Chapter `number`, laid out on first use; nil past either end of the book.
    private func chapterLayout(_ number: Int) -> PagedChapter? {
        if let layout = laidOut[number] { return layout }
        guard config.chapters.indices.contains(number) else { return nil }
        let layout = makeLayout(for: config.chapters[number], number: number)
        laidOut[number] = layout
        return layout
    }

    /// Lets go of chapters more than one away from the one being read, whose pages can't be on screen.
    private func trimLayouts() {
        guard let book else { return }
        laidOut = laidOut.filter { abs($0.key - book.number) <= 1 }
    }

    private func page(_ index: Int, of layout: PagedChapter) -> PageController {
        if let page = layout.cache[index] { return page }
        let page = PageController(index: index, layout: layout)
        page.textFrame = { [weak self] in self?.textFrame ?? .zero }
        page.footerFrame = { [weak self] in self?.footerFrame ?? .zero }
        page.backdrop.palette = config.palette
        page.backdrop.backdrop = config.backdrop
        let secondary = config.palette.secondaryInk
        page.header.textColor = secondary
        page.footer.textColor = secondary
        page.progress.textColor = secondary
        if layout.pages.indices.contains(index) {
            let text = PageTextView(page: layout.layouts[index], chapterText: layout.text, frame: textFrame)
            text.isEditable = false
            text.isSelectable = config.interactive
            text.isScrollEnabled = false
            text.backgroundColor = .clear
            text.textContainerInset = .zero
            text.tintColor = config.palette.accent
            text.dataDetectorTypes = []
            text.delegate = self
            text.accessibilityHint = "选中单词或词组即可查词；也可用辅助功能操作选择单词、查词或收藏。"
            // For UI tests: "page 2/3 4/12" is page 4 of 12 in chapter 2 of 3.
            text.accessibilityIdentifier = "page \(layout.number + 1)/\(max(config.chapterCount, 1)) \(index + 1)/\(layout.pages.count)"
            page.textView = text
            page.header.text = layout.chapter.title
            page.footer.text = "\(index + 1) / \(layout.pages.count)"
            let percent = Int(Double(index + 1) / Double(layout.pages.count) * 100)
            page.progress.text = String(localized: "第 \(layout.number + 1)/\(max(config.chapterCount, 1)) 章 · 本章 \(percent)%")
        }
        layout.cache[index] = page
        return page
    }

    // MARK: Turning

    override func page(beside page: UIViewController, forward: Bool) -> UIViewController? {
        guard let page = page as? PageController, let layout = page.layout else { return nil }
        if forward {
            if page.index + 1 < layout.pages.count { return self.page(page.index + 1, of: layout) }
            return chapterLayout(layout.number + 1).map { self.page(0, of: $0) }
        }
        if page.index > 0 { return self.page(page.index - 1, of: layout) }
        return chapterLayout(layout.number - 1).map { self.page($0.pages.count - 1, of: $0) }
    }

    override func willTurn() {
        selectionLookup.dismiss()
        config.onTurn()
    }

    override func reachedBoundary(forward: Bool) {
        selectionLookup.dismiss()
        config.onBoundary(forward)
    }

    override func turnsSettled() { trimLayouts() }

    private func show(_ index: Int, of layout: PagedChapter, forward: Bool, animated: Bool) {
        guard layout.pages.indices.contains(index) else { return }
        guard layout !== book || index != current else { reportPosition(); return }
        show(page(index, of: layout), forward: forward, animated: animated)
    }

    /// Makes the page current, adopting its chapter when the turn crossed into a neighbour.
    override func arrived(at page: UIViewController) {
        guard let page = page as? PageController, let layout = page.layout else { return }
        if layout !== book {
            book = layout
            config.chapter = layout.chapter
            config.chapterIndex = layout.number
            renderedKey?.chapterID = layout.chapter.id
            lastReported = nil
            flash.cancel()
            config.onChapterTurn(layout.number)
        }
        current = page.index
        reportPosition()
    }

    private func reportPosition() {
        guard let book, book.pages.indices.contains(current), lastReported != current else { return }
        lastReported = current
        let offset = book.pages[current].location
        let fraction = Double(current + 1) / Double(book.pages.count)
        // Never change SwiftUI state inside updateUIViewController.
        Task { @MainActor [weak self] in self?.config.onPosition(offset, fraction) }
    }

    // MARK: Tapping

    private var currentTextView: UITextView? { book?.cache[current]?.textView }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let text = currentTextView else { return false }
        tapFilter.began(touch, in: text)
        blankTap.touchBegan()
        return !UIAccessibility.isVoiceOverRunning
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, let text = currentTextView, tapFilter.isQuick else { return }
        let x = gesture.location(in: view).x / max(view.bounds.width, 1)
        let edge = x < 0.3 || x > 0.7
        if tapFilter.beganWithSelection || config.lookingUp {
            // Like the toolbars, the card (or a selection on its way to one) masks the page: a tap only closes it.
            selectionLookup.deselect()
            config.onDeselect()
            return
        } else if text.selectedRange.length > 0 {
            return // The second tap of a double tap selected a word.
        }
        guard config.interactive else { config.onTapBlank(); return }
        // Mid-turn the page under the finger is still moving: edges queue another turn, anything else is ignored.
        guard !pagerBusy(tapping: true) else {
            if edge { turn(forward: x > 0.7, tapping: true) }
            return
        }
        let location = gesture.location(in: text)
        if text.bounds.contains(location), let target = ReaderTextTools.link(at: location, in: text) {
            config.onTapLink(target)
        } else if edge {
            turn(forward: x > 0.7, tapping: true) // Turning also closes the lookup card.
        } else {
            blankTap.run { [weak self, weak text] in
                guard let self, let text, text.selectedRange.length == 0 else { return }
                self.config.onTapBlank()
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

    // MARK: Auto reading

    private func restartAutoTurn() {
        stopAutoTurn()
        guard let interval = config.autoTurnInterval else { return }
        let task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { return }
                self.turn(forward: true)
            }
        }
        autoTurn = (interval, task)
    }

    func stopAutoTurn() {
        blankTap.cancel()
        selectionLookup.cancel()
        autoTurn?.task.cancel()
        autoTurn = nil
    }
}

/// One page: backdrop, chapter title, the page's text, chapter progress and page number.
final class PageController: UIViewController {
    let index: Int
    private(set) weak var layout: PagedChapter?
    let backdrop = BackdropView()
    let header = UILabel()
    let footer = UILabel()
    let progress = UILabel()
    var textView: UITextView?
    var textFrame: () -> CGRect = { .zero }
    var footerFrame: () -> CGRect = { .zero }

    init(index: Int, layout: PagedChapter) {
        self.index = index
        self.layout = layout
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.addSubview(backdrop)
        for label in [header, footer, progress] {
            label.font = .systemFont(ofSize: 11)
            label.isAccessibilityElement = false
            view.addSubview(label)
        }
        footer.textAlignment = .right
        footer.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        progress.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        if let textView { view.addSubview(textView) }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        backdrop.frame = view.bounds
        let frame = textFrame()
        textView?.frame = frame
        header.frame = CGRect(x: frame.minX, y: frame.minY - 26, width: frame.width, height: 16)
        footer.frame = footerFrame()
        progress.frame = footer.frame
    }
}

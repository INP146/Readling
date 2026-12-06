import SwiftUI
import UIKit
import WebKit

/// Scrolling reading of a book whose chapters are web pages (EPUB), as `ReadingSurface` does it for text: the chapter
/// scrolls in its web view, with the chapters before and after it a screen above and below. Past the chapter's ends a
/// drag moves the whole stage instead of the page, so the chapters scroll on into each other; letting go there springs
/// on to the neighbour, whose web view (already loaded, and scrolled to where it opens) becomes the one being read.
/// So there are three web views at most, as in paged reading.
@MainActor
struct WebScrollSurface: UIViewControllerRepresentable {
    let book: WebBook
    var chapterIndex: Int
    var layout: ReaderLayout
    var palette: ReaderPalette
    var initialOffset: Int
    var jump: JumpRequest?
    /// Offsets of words still being learned in the chapter being read, underlined.
    var marks: [NSRange]
    /// Forms of those words, for marking them in the neighbouring chapters as they will be marked once open.
    var learningForms: Set<String>
    var lookingUp: Bool
    var interactive: Bool
    /// Points per second while auto reading.
    var autoScrollSpeed: Double?
    var onPosition: (_ offset: Int, _ fraction: Double) -> Void
    var onTapBlank: () -> Void
    var onScroll: () -> Void
    var onLookup: (ReadingSelection) -> Void
    var onDeselect: () -> Void
    /// Auto reading reached the end of the chapter and there is no next one to run on into (yet).
    var onReachEnd: () -> Void
    /// The reader scrolled on into a neighbouring chapter, which the surface already shows; its position follows.
    var onChapterTurn: (_ index: Int) -> Void
    var onTapLink: (String) -> Void

    func makeUIViewController(context: Context) -> WebScrollController { WebScrollController(self) }

    func updateUIViewController(_ controller: WebScrollController, context: Context) { controller.update(self) }

    static func dismantleUIViewController(_ controller: WebScrollController, coordinator: ()) { controller.close() }
}

final class WebScrollController: UIViewController {
    private var config: WebScrollSurface
    /// The chapter being read.
    private var chapter: Int
    /// The web views of the chapter being read and of the one either side of it.
    private var lives: [Int: WebChapter] = [:]
    /// Neighbours laid out and scrolled to where they open: the next at its start, the previous at its end.
    /// Only these can be scrolled on into.
    private var placed: Set<Int> = []
    /// Holds the web views a screen apart and clips them; moving its bounds moves them all.
    private let stage = UIView()
    /// How far the stage has moved: toward the next chapter when positive, toward the previous when negative.
    private var shift: CGFloat = 0 {
        didSet { if shift != oldValue { stage.bounds.origin.y = shift } }
    }
    private var style: WebChapterStyle?
    private var laidOutSize: CGSize = .zero
    /// The text at the top of the chapter being read, kept there when it is laid out again.
    private var anchor: Int
    /// The chapter being read is laid out and showing.
    private var opened = false
    private var lastJumpID: UUID?
    private var pendingJump: JumpRequest?
    private let blankTap = DeferredTap()
    private let selection = WebSelectionLookup()
    private var observation: NSKeyValueObservation?
    private var report: Task<Void, Never>?
    /// The page moved on while a report was on its way.
    private var reportAgain = false
    private var lastReported: (chapter: Int, offset: Int, fraction: Double)?
    /// Where the pan's translation stood when the page reached the end being pulled past, and which end.
    private var pull: (translation: CGFloat, forward: Bool)?
    /// Which neighbour letting go now would turn to: true for the next chapter, false for the previous one.
    private var armed: Bool?
    private let armFeedback = UIImpactFeedbackGenerator(style: .medium)
    private var settling = false
    private var spring: StageSpring?
    private var springLink: CADisplayLink?
    private var autoLink: CADisplayLink?
    private var lastTick: CFTimeInterval?
    private var autoCarry: CGFloat = 0
    private var reachedEnd = false

    init(_ config: WebScrollSurface) {
        self.config = config
        chapter = config.chapterIndex
        anchor = max(0, config.initialOffset)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "reading-scroll"
        stage.clipsToBounds = true
        view.addSubview(stage)
        selection.look = { [weak self] value in self?.config.onLookup(value) }
        selection.clear = { [weak self] in self?.config.onDeselect() }
        selection.unselect = { [weak self] in self?.web?.clearSelection() }
        view.addGestureRecognizer(selection.fingers)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in self.applyStyle() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.window != nil, view.bounds.width > 1 else { return }
        stage.frame = view.bounds
        let resized = laidOutSize != .zero && laidOutSize != view.bounds.size
        laidOutSize = view.bounds.size
        if lives.isEmpty { open(chapter, at: anchor) }
        place()
        applyStyle(force: resized) // At another size the chapters end elsewhere.
    }

    private var web: WebChapter? { lives[chapter] }

    private var insets: UIEdgeInsets { view.window?.safeAreaInsets ?? view.safeAreaInsets }

    /// A chapter's web view fills the screen, as the text view of a text chapter does: a drag that starts in the
    /// margins scrolls, and the scroll indicator runs down the screen's edge. The margins are the page's padding.
    private var chapterFrame: CGRect { CGRect(origin: .zero, size: view.bounds.size) }

    private var topInset: CGFloat { insets.top + 28 }

    /// Each chapter a screen from the one before it, the one being read in the middle.
    private func place() {
        let frame = chapterFrame
        for (number, web) in lives {
            web.webView.frame = frame.offsetBy(dx: 0, dy: CGFloat(number - chapter) * stage.bounds.height)
        }
    }

    // MARK: Chapters

    /// Starts over at a place in a chapter: the book just opened, or the contents or the progress bar chose it.
    private func open(_ number: Int, at offset: Int) {
        dropPull()
        selection.dismiss()
        observation = nil
        cancelReport()
        lives.values.forEach(release)
        lives = [:]
        placed = []
        chapter = number
        anchor = max(0, offset)
        opened = false
        lastReported = nil
        reachedEnd = false
        guard config.book.chapters.indices.contains(number) else { return }
        load(number)
    }

    private func load(_ number: Int) {
        let web = WebChapter(number: number, book: config.book, frame: chapterFrame)
        let scroll = web.webView.scrollView
        scroll.bounces = true
        scroll.alwaysBounceVertical = true
        scroll.decelerationRate = .normal
        scroll.panGestureRecognizer.addTarget(self, action: #selector(panned(_:)))
        web.webView.alpha = 0 // Until it is laid out and scrolled to its place.
        web.webView.tintColor = config.palette.accent
        web.onEvent = { [weak self] web, event in self?.handle(event, from: web) }
        web.onLaidOut = { [weak self] web in self?.laidOut(web) }
        web.setSelectable(config.interactive)
        stage.addSubview(web.webView)
        lives[number] = web
        if let style { web.apply(style) }
        setRole(of: web)
        place()
    }

    private func release(_ web: WebChapter) {
        web.webView.scrollView.panGestureRecognizer.removeTarget(self, action: #selector(panned(_:)))
        web.close()
    }

    /// Only the chapter being read takes touches and is read out; its neighbours are pictures of where it leads.
    private func setRole(of web: WebChapter) {
        let reading = web.number == chapter
        web.webView.isUserInteractionEnabled = reading
        web.webView.accessibilityElementsHidden = !reading
        web.webView.accessibilityIdentifier = reading ? "chapter \(web.number + 1)" : nil
        let scroll = web.webView.scrollView
        scroll.showsVerticalScrollIndicator = reading
        scroll.verticalScrollIndicatorInsets = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        scroll.scrollsToTop = reading // A tap on the status bar goes to one scroll view only.
    }

    /// A chapter is laid out (again): it goes to its place, the one being read where reading was, the next at its
    /// start, the previous at its end.
    private func laidOut(_ web: WebChapter) {
        let number = web.number
        guard lives[number] === web else { return }
        setRole(of: web)
        Task { @MainActor in
            guard self.lives[number] === web else { return }
            if number == self.chapter {
                await web.scroll(to: self.anchor, inset: self.topInset)
                guard self.lives[number] === web, number == self.chapter else { return }
                web.mark("readling-learning", self.config.marks)
                if !self.opened {
                    self.opened = true
                    UIView.animate(withDuration: 0.15) { web.webView.alpha = 1 }
                    self.observe()
                    if self.pendingJump != nil { self.runPendingJump() }
                }
                self.reportSoon()
                self.keepNeighbours()
            } else {
                if number < self.chapter { await web.scrollToEnd() } else { await web.scroll(to: 0, inset: self.topInset) }
                guard self.lives[number] === web, number != self.chapter else { return }
                web.mark("readling-learning", self.marks(for: number))
                self.placed.insert(number)
                web.webView.alpha = 1
            }
        }
    }

    /// Keeps the chapters either side of the one being read loaded, and lets go of those further away: their web
    /// views go on to the chapters now needed.
    private func keepNeighbours() {
        for (number, web) in lives where abs(number - chapter) > 1 {
            release(web)
            lives[number] = nil
            placed.remove(number)
        }
        for number in [chapter + 1, chapter - 1] where lives[number] == nil && config.book.chapters.indices.contains(number) {
            load(number)
        }
    }

    private func marks(for number: Int) -> [NSRange] {
        guard !config.learningForms.isEmpty, config.book.chapters.indices.contains(number) else { return [] }
        let text = config.book.chapters[number].text
        return ReaderTextTools.markedRanges(in: text, words: ReadingSurface.englishWordRanges(in: text), forms: config.learningForms)
    }

    /// The neighbour the stage came to rest on is the chapter being read from here on. Nothing is loaded for it: its
    /// web view shows it already, and the chapter left behind is where a neighbour belongs, at the end it was left by.
    private func adopt(forward: Bool) {
        let number = chapter + (forward ? 1 : -1)
        guard lives[number] != nil, placed.contains(number) else { shift = 0; return }
        selection.dismiss()
        blankTap.cancel()
        observation = nil
        cancelReport()
        let left = chapter
        chapter = number
        placed.remove(number)
        placed.insert(left)
        anchor = forward ? 0 : max(0, config.book.chapters[number].text.utf16.count - 1)
        shift = 0
        place()
        lives.values.forEach(setRole)
        reachedEnd = false
        lastReported = nil
        observe()
        keepNeighbours()
        config.onChapterTurn(number)
        config.onPosition(anchor, forward ? 0 : 1)
        reportSoon()
    }

    // MARK: Updates

    private func applyStyle(force: Bool = false) {
        guard !lives.isEmpty else { return }
        let traits = view.traitCollection
        let theme = traits.userInterfaceStyle == .dark ? config.palette.night : config.palette.day
        let style = WebChapterStyle(layout: config.layout, ink: config.palette.ink.resolvedColor(with: traits).cssColor,
                                    accent: config.palette.accent.resolvedColor(with: traits).cssColor, isDark: theme.isDark, paged: false,
                                    topInset: topInset, bottomInset: insets.bottom + 120,
                                    leftInset: insets.left + CGFloat(config.layout.margin),
                                    rightInset: insets.right + CGFloat(config.layout.margin))
        guard force || style != self.style else { return }
        self.style = style
        // The chapters are laid out anew and go back to their places (`laidOut`).
        dropPull()
        placed = []
        for web in lives.values {
            web.webView.tintColor = config.palette.accent
            web.apply(style, force: true)
            setRole(of: web)
        }
    }

    func update(_ value: WebScrollSurface) {
        let old = config
        config = value
        if old.lookingUp && !value.lookingUp { selection.cardClosed() }
        if old.interactive != value.interactive { lives.values.forEach { $0.setSelectable(value.interactive) } }
        if value.chapterIndex != chapter {
            // Opened elsewhere by the contents or the progress bar; scrolling on into a chapter reports it first.
            if lives.isEmpty {
                chapter = value.chapterIndex
                anchor = max(0, value.initialOffset)
            } else {
                pendingJump = nil
                open(value.chapterIndex, at: value.initialOffset)
            }
        } else if old.marks != value.marks, opened {
            web?.mark("readling-learning", value.marks)
        }
        if old.learningForms != value.learningForms {
            for number in placed { lives[number]?.mark("readling-learning", marks(for: number)) }
        }
        if let jump = value.jump, jump.id != lastJumpID {
            lastJumpID = jump.id
            pendingJump = jump
            if opened { runPendingJump() }
        }
        if old.layout != value.layout || old.palette != value.palette { applyStyle() }
        if value.autoScrollSpeed != nil { startAutoScroll() } else { stopAutoScroll() }
    }

    func close() {
        stopAutoScroll()
        stopSpring()
        selection.cancel()
        blankTap.cancel()
        observation = nil
        cancelReport()
        lives.values.forEach(release)
        lives = [:]
        placed = []
    }

    private func runPendingJump() {
        guard let jump = pendingJump, let web else { return }
        pendingJump = nil
        dropPull()
        anchor = jump.offset
        Task { @MainActor in
            await web.scroll(to: jump.offset, inset: topInset)
            if jump.highlight, config.book.chapters.indices.contains(web.number) {
                let words = ReadingSurface.englishWordRanges(in: config.book.chapters[web.number].text)
                web.flash(words.first { NSLocationInRange(jump.offset, $0) } ?? NSRange(location: jump.offset, length: 1))
            }
            reportSoon()
        }
    }

    // MARK: Position

    private func minimumY(_ scroll: UIScrollView) -> CGFloat { 0 }

    private func maximumY(_ scroll: UIScrollView) -> CGFloat { max(0, scroll.contentSize.height - scroll.bounds.height) }

    private func observe() {
        observation = web?.webView.scrollView.observe(\.contentOffset) { [weak self] scroll, _ in
            MainActor.assumeIsolated { self?.scrolled(scroll) }
        }
    }

    private func scrolled(_ scroll: UIScrollView) {
        guard scroll === web?.webView.scrollView else { return }
        followPull(scroll)
        if settling { hold(scroll) }
        reportSoon()
    }

    private func cancelReport() {
        report?.cancel()
        report = nil
        reportAgain = false
    }

    /// Reports where reading is a moment from now, and again every moment while the page keeps moving (scrolling
    /// by itself for minutes on end, when auto reading).
    private func reportSoon() {
        guard report == nil else { reportAgain = true; return }
        report = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            guard self.opened, let web = self.web else { self.report = nil; return }
            let number = web.number
            let offset = await web.offsetAtTop(inset: self.topInset)
            guard !Task.isCancelled, self.chapter == number, self.lives[number] === web else { return }
            self.report = nil
            if self.reportAgain {
                self.reportAgain = false
                self.reportSoon()
            }
            self.anchor = offset
            let scroll = web.webView.scrollView
            let scrollable = self.maximumY(scroll) - self.minimumY(scroll)
            let read = scrollable > 1 ? min(1, max(0, (scroll.contentOffset.y - self.minimumY(scroll)) / scrollable)) : 1
            let fraction = (Double(read) * 100).rounded() / 100
            if let last = self.lastReported, last.chapter == number, last.offset == offset, last.fraction == fraction { return }
            self.lastReported = (number, offset, fraction)
            self.config.onPosition(offset, fraction)
        }
    }

    // MARK: Neighbouring chapters

    /// How far into a neighbouring chapter the reader pulls before letting go turns to it.
    private static let turnThreshold: CGFloat = 0

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        guard let scroll = web?.webView.scrollView, gesture === scroll.panGestureRecognizer else { return }
        switch gesture.state {
        case .began:
            selection.dismiss()
            pull = nil
            armed = nil
            armFeedback.prepare()
            config.onScroll()
        case .ended, .cancelled, .failed:
            pull = nil
            let turn = armed
            armed = nil
            guard shift != 0 else { return }
            // The page stays at its end; the stage springs on to the neighbour or back. The scroll view only now
            // starts to coast from the finger's speed, which is stopped once it has.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.settling else { return }
                scroll.setContentOffset(CGPoint(x: 0, y: min(self.maximumY(scroll), max(self.minimumY(scroll), scroll.contentOffset.y))),
                                        animated: false)
            }
            let velocity = -gesture.velocity(in: view).y
            let height = stage.bounds.height
            if shift > 0 {
                settle(to: turn == true ? height : 0, velocity: velocity, turning: turn == true ? true : nil)
            } else {
                settle(to: turn == false ? -height : 0, velocity: velocity, turning: turn == false ? false : nil)
            }
        default:
            break
        }
    }

    /// While a finger pulls past an end of the page, holds the page there and moves the stage with the finger instead.
    private func followPull(_ scroll: UIScrollView) {
        guard !settling, [.began, .changed].contains(scroll.panGestureRecognizer.state) else { return }
        let translation = scroll.panGestureRecognizer.translation(in: view).y
        let y = scroll.contentOffset.y
        let top = minimumY(scroll), bottom = maximumY(scroll)
        if pull == nil {
            // The finger has already gone this far past the end.
            if placed.contains(chapter + 1), y > bottom + 0.5 {
                pull = (translation + (y - bottom), true)
            } else if placed.contains(chapter - 1), y < top - 0.5 {
                pull = (translation - (top - y), false)
            } else {
                return
            }
        }
        guard let pull else { return }
        let shift = pull.forward ? max(0, pull.translation - translation) : min(0, pull.translation - translation)
        self.shift = shift
        if shift == 0 {
            self.pull = nil // Back within the page, which scrolls as usual again.
        } else {
            let end = pull.forward ? bottom : top
            if abs(scroll.contentOffset.y - end) > 0.01 { scroll.contentOffset.y = end }
        }
        let now: Bool? = shift != 0 && abs(shift) >= Self.turnThreshold ? pull.forward : nil
        guard now != armed else { return }
        armed = now
        if now != nil {
            armFeedback.impactOccurred()
            armFeedback.prepare()
        }
    }

    /// Keeps the page within its ends while the stage moves by itself.
    private func hold(_ scroll: UIScrollView) {
        let y = min(maximumY(scroll), max(minimumY(scroll), scroll.contentOffset.y))
        if abs(scroll.contentOffset.y - y) > 0.01 { scroll.contentOffset.y = y }
    }

    /// Springs the stage to `target` from the speed the finger let go at, then makes the neighbour it came to rest on
    /// the chapter being read.
    private func settle(to target: CGFloat, velocity: CGFloat, turning: Bool?) {
        guard abs(target - shift) > 0.5 else {
            shift = target
            if let turning { adopt(forward: turning) }
            return
        }
        settling = true
        stage.isUserInteractionEnabled = false // A touch mid-spring would land on where things are headed.
        spring = StageSpring(from: shift, to: target, velocity: velocity, turning: turning)
        if springLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(springTick(_:)))
            link.add(to: .main, forMode: .common)
            springLink = link
        }
    }

    @objc private func springTick(_ link: CADisplayLink) {
        guard var spring else { stopSpring(); return }
        if spring.start == nil { spring.start = link.timestamp }
        let elapsed = link.targetTimestamp - (spring.start ?? link.timestamp)
        let (position, done) = spring.position(at: elapsed)
        self.spring = spring
        shift = position
        guard done else { return }
        stopSpring()
        if let turning = spring.turning { adopt(forward: turning) }
    }

    private func stopSpring() {
        springLink?.invalidate()
        springLink = nil
        spring = nil
        settling = false
        stage.isUserInteractionEnabled = true
    }

    /// Puts the stage back on the chapter being read.
    private func dropPull() {
        stopSpring()
        shift = 0
        pull = nil
        armed = nil
    }

    // MARK: Events

    private func handle(_ event: WebChapterEvent, from web: WebChapter) {
        guard web.number == chapter, lives[chapter] === web else { return }
        switch event {
        case .ready:
            break
        case .tap(_, let selected):
            if selected || config.lookingUp {
                // Like the toolbars, the card (or a selection on its way to one) masks the page: a tap only closes it.
                selection.dismiss()
                web.clearSelection()
                config.onDeselect()
            } else if !config.interactive {
                config.onTapBlank()
            } else {
                blankTap.run { [weak self] in self?.config.onTapBlank() }
            }
        case .doubleTap:
            blankTap.touchBegan()
        case .select:
            blankTap.cancel()
            if let value = event.selection(in: web.webView) { selection.changed(value) }
        case .deselect:
            selection.gone()
        case .link(let url):
            // Under the card or the toolbars a link is a tap like any other: it closes them.
            guard !config.lookingUp, config.interactive else {
                handle(.tap(.zero, selected: false), from: web)
                return
            }
            if let path = BookSchemeHandler.path(of: url) {
                config.onTapLink(path + (url.fragment.map { "#" + $0 } ?? ""))
            } else {
                config.onTapLink(url.absoluteString)
            }
        }
    }

    // MARK: Auto reading

    private func startAutoScroll() {
        guard autoLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(autoStep(_:)))
        link.add(to: .main, forMode: .common)
        autoLink = link
        lastTick = nil
        reachedEnd = false
    }

    private func stopAutoScroll() {
        autoLink?.invalidate()
        autoLink = nil
    }

    @objc private func autoStep(_ link: CADisplayLink) {
        defer { lastTick = link.timestamp }
        guard let speed = config.autoScrollSpeed, let last = lastTick, opened, !settling, let scroll = web?.webView.scrollView,
              !scroll.isDragging, !scroll.isDecelerating else { return }
        // Whole pixels only, so text never renders between pixel rows.
        let scale = view.traitCollection.displayScale
        autoCarry += CGFloat(speed * (link.timestamp - last)) * scale
        let step = autoCarry.rounded(.down)
        guard step >= 1 else { return }
        autoCarry -= step
        let limit = maximumY(scroll)
        if scroll.contentOffset.y >= limit - 0.5 {
            // With the next chapter below, reading runs on until it fills the screen, and it is the one being read.
            if placed.contains(chapter + 1) {
                shift = min(stage.bounds.height, shift + step / scale)
                if shift >= stage.bounds.height { adopt(forward: true) }
                return
            }
            guard !reachedEnd else { return }
            reachedEnd = true
            config.onReachEnd()
            return
        }
        scroll.contentOffset.y = min(limit, scroll.contentOffset.y + step / scale)
    }
}

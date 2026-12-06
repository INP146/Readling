import SwiftUI
import UIKit

/// Page-by-page reading of a book whose chapters are web pages (EPUB).
///
/// A chapter is laid out once by WebKit, in columns one page wide, in a web view three pages wide and clipped to its
/// middle (`readling.js`): scrolled to page N, it paints N with N−1 and N+1 beside it. Pages are pictures of those
/// columns, so turning (curl, slide, cover, as for text through `PageTurningController`) moves only pictures; the page
/// reading settles on gets the live web view on top of its picture, for selecting words and following links. A chapter
/// has one live web view; the chapter being read and the one either side of it are loaded, so a turn into either
/// has its page ready, and there are at most three web views (and web content processes) at a time
/// (docs/epub-webview-design.md).
@MainActor
struct WebPagedSurface: UIViewControllerRepresentable {
    let book: WebBook
    var chapterIndex: Int
    var layout: ReaderLayout
    var palette: ReaderPalette
    var backdrop: ReaderBackdrop
    var backdropVersion: Int
    var turn: PageTurn
    var initialOffset: Int
    var jump: JumpRequest?
    /// Forms of the words still being learned; every occurrence is underlined, in the chapter being read and in
    /// its neighbours alike, so a page turned to across a chapter's end shows them from the start.
    var learningForms: Set<String>
    var lookingUp: Bool
    var interactive: Bool
    var autoTurnInterval: Double?
    var onPosition: (_ offset: Int, _ fraction: Double) -> Void
    var onTapBlank: () -> Void
    var onTurn: () -> Void
    var onLookup: (ReadingSelection) -> Void
    var onDeselect: () -> Void
    var onChapterTurn: (_ index: Int) -> Void
    var onBoundary: (_ forward: Bool) -> Void
    var onTapLink: (String) -> Void

    func makeUIViewController(context: Context) -> WebPagerController { WebPagerController(self) }

    func updateUIViewController(_ controller: WebPagerController, context: Context) { controller.update(self) }

    static func dismantleUIViewController(_ controller: WebPagerController, coordinator: ()) { controller.close() }
}

/// A page of a chapter.
struct WebPageKey: Hashable {
    var chapter: Int
    var page: Int
}

final class WebPagerController: PageTurningController, UIGestureRecognizerDelegate {
    private var config: WebPagedSurface
    /// The live web view of each chapter that has one: the chapter being read and the one either side of it.
    private var lives: [Int: WebChapter] = [:]
    /// Live web views no page holds wait here, under the pages and in the window, clipped to a page, so WebKit keeps
    /// painting them (and their snapshots have something to show).
    private let stage = UIView()
    /// Pictures of pages, for pages that aren't live. Kept for pages near the one being read.
    private var pictures: [WebPageKey: UIImage] = [:]
    /// Pages waiting for their picture.
    private var queue: [WebPageKey] = []
    private var rendering: Task<Void, Never>?
    /// Above zero while a web view is being scrolled to the page it goes live on: no pictures are taken meanwhile,
    /// since taking one may scroll it elsewhere.
    private var renderHolds = 0
    /// A turn waiting for its page's picture, and turns asked for while it waits: + forward, − back.
    private var heldTurn: Task<Void, Never>?
    private var heldTurns = 0
    /// When the touch our tap recognizer is following went down.
    private var touchBegan: CFTimeInterval = 0
    /// The page holding the live web view; nil while pages turn.
    private weak var livePage: WebPageController?
    private var attaching: Task<Void, Never>?
    private var style: WebChapterStyle?
    private var renderedKey: RenderKey?
    /// Whether the first page has been shown with its web view in it. Until then the surface is see-through: the live
    /// web views loading on the stage, and the first page still empty, are not to be seen.
    private var opened = false
    /// The place to keep on screen when pages are laid out again.
    private var anchor: Int
    private var chapter: Int
    private var pendingJump: JumpRequest?
    private var lastJumpID: UUID?
    private var lastReported: WebPageKey?
    private let blankTap = DeferredTap()
    private let selection = WebSelectionLookup()
    private var autoTurn: (interval: Double, task: Task<Void, Never>)?
    private var showSerial = 0

    private struct RenderKey: Equatable {
        var style: WebChapterStyle
        var palette: ReaderPalette
        var bounds: CGSize
        var insets: UIEdgeInsets
    }

    init(_ config: WebPagedSurface) {
        self.config = config
        anchor = max(0, config.initialOffset)
        chapter = config.chapterIndex
        super.init(turnStyle: config.turn)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "reading-pages"
        // Hidden until revealed, from touches (a view this faint takes none) and from VoiceOver alike.
        view.alpha = 0
        view.accessibilityElementsHidden = true
        Task { @MainActor [weak self] in
            // Should the first page never take its web view, the surface isn't kept from view for long.
            try? await Task.sleep(for: .seconds(1.5))
            self?.reveal()
        }
        stage.clipsToBounds = true
        stage.isUserInteractionEnabled = false
        stage.accessibilityElementsHidden = true
        view.addSubview(stage)
        setUpTurning()
        // Taps on the live page reach us from its script; this one hears every other tap.
        let tap = UITapGestureRecognizer(target: self, action: #selector(tappedOutsideText(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
        // A press on the live page selects a word by itself. One that began just before the web view got there (a
        // turn had only just landed) would go nowhere, so it is ours to make the same selection.
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressedOutsideText(_:)))
        press.cancelsTouchesInView = false
        press.delegate = self
        view.addGestureRecognizer(press)
        selection.look = { [weak self] value in
            guard let self else { return }
            // A page turned away meanwhile keeps no selection behind.
            guard self.livePage != nil, self.livePage === self.currentPage, !self.pagerBusy(tapping: true) else {
                self.selection.dismiss()
                return
            }
            self.config.onLookup(value)
        }
        selection.clear = { [weak self] in self?.config.onDeselect() }
        selection.unselect = { [weak self] in self?.livePage.flatMap { self?.lives[$0.chapter] }?.clearSelection() }
        view.addGestureRecognizer(selection.fingers)
        // Day and night resolve the palette differently; the pages' colours are written into their style.
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in self.renderIfNeeded() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        stage.frame = textFrame
        renderIfNeeded()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        renderIfNeeded()
    }

    func update(_ value: WebPagedSurface) {
        let old = config
        config = value
        if old.lookingUp && !value.lookingUp { selection.cardClosed() }
        if old.backdrop != value.backdrop || old.backdropVersion != value.backdropVersion {
            for page in pages { page.backdrop.backdrop = value.backdrop; page.backdrop.refresh() }
        }
        if old.interactive != value.interactive { lives.values.forEach { $0.setSelectable(value.interactive) } }
        if old.learningForms != value.learningForms {
            for web in lives.values { web.learningForms = value.learningForms }
            Task { @MainActor in
                for (number, web) in self.lives where web.pageCount != nil {
                    await web.markLearning()
                    if self.lives[number] === web { self.refreshPictures(of: number) }
                }
                self.requestBoundaryPictures()
            }
        }
        if value.chapterIndex != chapter, renderedKey != nil {
            // Opened elsewhere by the contents or the progress bar; turns into a chapter report their own index first.
            chapter = value.chapterIndex
            pendingJump = nil
            reopen(at: max(0, value.initialOffset), in: chapter, flash: false)
        }
        if let jump = value.jump, jump.id != lastJumpID {
            lastJumpID = jump.id
            pendingJump = jump
            cancelQueuedTurns()
            cancelHeldTurns()
            if renderedKey != nil { runPendingJump() }
        }
        renderIfNeeded()
        if value.autoTurnInterval != autoTurn?.interval { restartAutoTurn() }
    }

    private func reveal() {
        guard !opened else { return }
        opened = true
        view.accessibilityElementsHidden = false
        // A turn may start while it fades in.
        UIView.animate(withDuration: 0.15, delay: 0, options: [.allowUserInteraction]) { self.view.alpha = 1 }
    }

    func close() {
        stopAutoTurn()
        cancelHeldTurns()
        rendering?.cancel()
        attaching?.cancel()
        lives.values.forEach { $0.close() }
        lives = [:]
        pictures = [:]
    }

    private var pages: [WebPageController] {
        (children.flatMap { [$0] + $0.children }).compactMap { $0 as? WebPageController }
    }

    // MARK: Geometry (the same page as text pages have)

    private var safeInsets: UIEdgeInsets { view.window?.safeAreaInsets ?? view.safeAreaInsets }
    private var footerBottomSpace: CGFloat { max(safeInsets.bottom, 12) + 4 }
    private var footerGap: CGFloat {
        ReaderTypography.font(config.layout.typeface, size: 20).lineHeight * CGFloat(config.layout.lineSpacing)
    }

    fileprivate var textFrame: CGRect {
        let insets = safeInsets
        let margin = CGFloat(config.layout.margin)
        return CGRect(x: insets.left + margin, y: insets.top + 34,
                      width: max(1, view.bounds.width - insets.left - insets.right - margin * 2),
                      height: max(1, view.bounds.height - insets.top - 34 - footerBottomSpace - 16 - footerGap))
    }

    fileprivate var footerFrame: CGRect {
        let text = textFrame
        return CGRect(x: text.minX, y: view.bounds.height - footerBottomSpace - 16, width: text.width, height: 16)
    }

    /// A live web view's frame inside a page-sized clip: three pages wide, the middle one showing.
    private var liveFrame: CGRect {
        let size = textFrame.size
        return CGRect(x: -size.width, y: 0, width: size.width * 3, height: size.height)
    }

    // MARK: Layout

    private func currentStyle() -> WebChapterStyle {
        let traits = view.traitCollection
        let theme = traits.userInterfaceStyle == .dark ? config.palette.night : config.palette.day
        return WebChapterStyle(layout: config.layout, ink: config.palette.ink.resolvedColor(with: traits).cssColor,
                               accent: config.palette.accent.resolvedColor(with: traits).cssColor, isDark: theme.isDark, paged: true,
                               pageWidth: textFrame.width)
    }

    private func renderIfNeeded() {
        guard isViewLoaded, view.bounds.width > 1, view.bounds.height > 1, view.window != nil else { return }
        let key = RenderKey(style: currentStyle(), palette: config.palette, bounds: view.bounds.size, insets: safeInsets)
        guard key != renderedKey else { return }
        renderedKey = key
        style = key.style
        // Pictures of the old layout are of no use now.
        pictures = [:]
        queue = []
        detachLive()
        for web in lives.values {
            web.webView.frame = liveFrame
            web.webView.tintColor = config.palette.accent
            web.apply(key.style)
        }
        for page in pages { page.restyle(palette: config.palette); page.picture = nil }
        reopen(at: anchor, in: chapter, flash: false)
        if pendingJump != nil { runPendingJump() }
    }

    /// Shows the page holding `offset` once the chapter is laid out, without animation.
    private func reopen(at offset: Int, in number: Int, flash: Bool) {
        showSerial += 1
        let serial = showSerial
        guard let web = live(number) else { return }
        web.whenLaidOut { [weak self] in
            Task { @MainActor in
                guard let self, serial == self.showSerial else { return }
                // Nil if the chapter's process ended meanwhile; it reopens here once loaded again (`reloading`).
                guard let index = await web.page(of: offset), serial == self.showSerial else { return }
                self.anchor = offset
                self.lastReported = nil
                self.detachLive()
                self.show(self.makePage(number, index), forward: true, animated: false)
                if flash { web.flashWord(at: offset) }
            }
        }
    }

    private func runPendingJump() {
        guard let jump = pendingJump else { return }
        pendingJump = nil
        if config.chapterIndex != chapter { chapter = config.chapterIndex }
        reopen(at: jump.offset, in: chapter, flash: jump.highlight)
    }

    // MARK: Live web views

    /// The chapter's live web view, loading it if it has none.
    private func live(_ number: Int) -> WebChapter? {
        if let web = lives[number] { return web }
        guard config.book.chapters.indices.contains(number), let style else { return nil }
        let web = WebChapter(number: number, book: config.book, frame: liveFrame)
        web.onEvent = { [weak self] web, event in self?.handle(event, from: web) }
        web.onLaidOut = { [weak self] web in self?.laidOut(web) }
        web.onReload = { [weak self] web in self?.reloading(web) }
        web.setSelectable(config.interactive)
        web.learningForms = config.learningForms
        web.webView.tintColor = config.palette.accent
        web.apply(style)
        stage.addSubview(web.webView)
        lives[number] = web
        return web
    }

    /// A chapter knows its pages (again): pages made before it did get their numbers, and the pages a turn across
    /// its boundary lands on get their pictures.
    private func laidOut(_ web: WebChapter) {
        guard lives[web.number] === web, let count = web.pageCount else { return }
        if web.number == chapter { keepNeighbours() }
        for page in pages where page.chapter == web.number { page.label(of: count) }
        requestBoundaryPictures()
        refreshNeighbours()
        render()
    }

    /// A chapter's web content process ended and it is loading again. Its pictures still hold: the layout is the
    /// same. The chapter being read reopens where reading was once laid out; the page shows its picture till then.
    private func reloading(_ web: WebChapter) {
        guard lives[web.number] === web, web.number == chapter else { return }
        reopen(at: anchor, in: chapter, flash: false)
    }

    /// Keeps the chapters either side of the one being read loaded, and lets go of those further away: their web
    /// views go on to the chapters now needed, so turning chapter after chapter starts no new web content process.
    private func keepNeighbours() {
        for (number, web) in lives where abs(number - chapter) > 1 && web.webView.superview === stage {
            web.close()
            lives[number] = nil
        }
        queue.removeAll { abs($0.chapter - chapter) > 1 }
        _ = live(chapter + 1)
        _ = live(chapter - 1)
    }

    /// Moves the live web view back under the pages; the page keeps (or gets) its picture.
    private func detachLive() {
        attaching?.cancel()
        attaching = nil
        guard let page = livePage else { return }
        livePage = nil
        if let web = lives[page.chapter], web.webView.superview !== stage {
            web.clearSelection()
            web.webView.frame = liveFrame
            stage.addSubview(web.webView)
        }
    }

    /// Once turns have stopped: the live web view goes into the page being read, showing that page, and the pictures
    /// around it are taken.
    private func scheduleAttach() {
        attaching?.cancel()
        attaching = Task { @MainActor [weak self] in
            await Task.yield()
            // A scroll-style pager decelerates after the turn has landed; wait for it to stop. A finger resting on the
            // page doesn't hold this up: it may be pressing on a word.
            for _ in 0..<40 where self?.pagerBusy(tapping: true) == true { try? await Task.sleep(for: .milliseconds(50)) }
            guard let self, !Task.isCancelled, !self.pagerBusy(tapping: true), let page = self.currentPage as? WebPageController,
                  self.livePage !== page, let web = self.live(page.chapter) else { return }
            guard await web.laidOut() else { return } // Closed before it was laid out.
            guard !Task.isCancelled, self.currentPage === page, !self.pagerBusy(tapping: true) else { return }
            // One thing scrolls a web view at a time: picture taking stops until this one is in its page.
            self.renderHolds += 1
            defer {
                self.renderHolds -= 1
                self.render()
            }
            self.rendering?.cancel()
            await self.rendering?.value
            guard !Task.isCancelled, self.currentPage === page, !self.pagerBusy(tapping: true) else { return }
            let count = web.pageCount ?? 1
            let index = min(page.index, count - 1)
            await web.show(page: index)
            guard !Task.isCancelled, self.currentPage === page, !self.pagerBusy(tapping: true) else { return }
            page.host(web, frame: self.liveFrame, pageCount: count)
            self.livePage = page
            self.reveal()
            self.reportPosition(WebPageKey(chapter: page.chapter, page: index), count: count)
            self.keepNeighbours()
            await self.takePictures(around: WebPageKey(chapter: page.chapter, page: index), from: web)
            self.dropFarPictures(around: WebPageKey(chapter: page.chapter, page: index))
            self.requestBoundaryPictures()
        }
    }

    // MARK: Pictures

    /// Pictures of the page a web view shows and of those either side of it.
    private func takePictures(around key: WebPageKey, from web: WebChapter) async {
        let count = web.pageCount ?? 1
        for side in [0, 1, -1] where (0..<count).contains(key.page + side) {
            let neighbour = WebPageKey(chapter: key.chapter, page: key.page + side)
            guard pictures[neighbour] == nil, let image = await web.snapshot(side: side) else { continue }
            guard web.shownPage == key.page else { return } // Scrolled elsewhere meanwhile.
            deliver(image, for: neighbour)
        }
    }

    private func deliver(_ image: UIImage, for key: WebPageKey) {
        pictures[key] = image
        queue.removeAll { $0 == key }
        for page in pages where page.key == key { page.picture = image }
    }

    /// Asks for the pages a turn out of the chapter lands on, the next chapter's first and the previous one's last,
    /// as soon as those chapters are laid out and wherever in the chapter reading is: by the time reading gets to
    /// the boundary, they are there.
    private func requestBoundaryPictures() {
        if lives[chapter + 1]?.pageCount != nil { request(WebPageKey(chapter: chapter + 1, page: 0)) }
        if let previous = lives[chapter - 1]?.pageCount { request(WebPageKey(chapter: chapter - 1, page: previous - 1)) }
    }

    private func request(_ key: WebPageKey) {
        guard pictures[key] == nil, !queue.contains(key) else { return }
        queue.append(key)
        render()
    }

    /// Takes the pictures asked for, one web view scroll at a time; a web view that is live in its page isn't moved.
    private func render() {
        guard rendering == nil, renderHolds == 0 else { return }
        rendering = Task { @MainActor [weak self] in
            defer { self?.rendering = nil }
            while let self, !Task.isCancelled, let key = self.queue.first(where: { self.canRender($0) }) {
                guard let web = self.lives[key.chapter], let count = web.pageCount else { break }
                guard (0..<count).contains(key.page) else { self.queue.removeAll { $0 == key }; continue }
                if let shown = web.shownPage, abs(shown - key.page) <= 1 {
                    let image = await web.snapshot(side: key.page - shown)
                    // Scrolled elsewhere meanwhile: the picture may be of another page.
                    guard !Task.isCancelled, web.shownPage == shown else { continue }
                    if let image { self.deliver(image, for: key) }
                } else {
                    await web.show(page: key.page)
                    guard !Task.isCancelled, web.webView.superview === self.stage else { continue }
                    await self.takePictures(around: key, from: web)
                }
                self.queue.removeAll { $0 == key }
            }
        }
    }

    /// Whether the picture can be taken now: its chapter is laid out, and its web view is free to scroll (or shows the
    /// page or one beside it already).
    private func canRender(_ key: WebPageKey) -> Bool {
        guard let web = lives[key.chapter], web.pageCount != nil else {
            if abs(key.chapter - chapter) <= 1 { _ = live(key.chapter) }
            return false
        }
        if web.webView.superview === stage { return true }
        guard let shown = web.shownPage else { return false }
        return abs(shown - key.page) <= 1
    }

    /// Keeps pictures of pages two turns away at most (each is a full-resolution page, megabytes).
    private func dropFarPictures(around key: WebPageKey) {
        let previousCount = lives[key.chapter - 1]?.pageCount ?? 0
        pictures = pictures.filter { entry in
            switch entry.key.chapter - key.chapter {
            case 0: abs(entry.key.page - key.page) <= 2
            case 1: entry.key.page <= 1
            case -1: entry.key.page >= previousCount - 2
            default: false
            }
        }
    }

    /// The chapter's marks changed: its pictures show the old ones.
    private func refreshPictures(of number: Int) {
        let stale = pictures.keys.filter { $0.chapter == number }
        stale.forEach { pictures[$0] = nil }
        for page in pages where page.chapter == number && page !== livePage { page.picture = nil; request(page.key) }
    }

    // MARK: Pages

    private func makePage(_ number: Int, _ index: Int) -> WebPageController {
        let page = WebPageController(key: WebPageKey(chapter: number, page: index), title: config.book.chapters[number].title,
                                     chapterCount: config.book.chapters.count, pageCount: lives[number]?.pageCount)
        page.textFrame = { [weak self] in self?.textFrame ?? .zero }
        page.footerFrame = { [weak self] in self?.footerFrame ?? .zero }
        page.backdrop.palette = config.palette
        page.backdrop.backdrop = config.backdrop
        page.restyle(palette: config.palette)
        if let picture = pictures[page.key] { page.picture = picture } else { request(page.key) }
        return page
    }

    override func page(beside page: UIViewController, forward: Bool) -> UIViewController? {
        guard let page = page as? WebPageController, let count = lives[page.chapter]?.pageCount else { return nil }
        if forward {
            if page.index + 1 < count { return makePage(page.chapter, page.index + 1) }
            guard config.book.chapters.indices.contains(page.chapter + 1) else { return nil }
            return makePage(page.chapter + 1, 0)
        }
        if page.index > 0 { return makePage(page.chapter, page.index - 1) }
        // The last page of a chapter is only known once it's laid out.
        guard let previous = lives[page.chapter - 1]?.pageCount else {
            _ = live(page.chapter - 1)
            return nil
        }
        return makePage(page.chapter - 1, previous - 1)
    }

    /// A scroll-style pager asks for a page's neighbours once, as the page lands, and keeps a "none" it got then;
    /// a chapter that has since been laid out may have them now.
    private func refreshNeighbours() {
        guard turnStyle == .slide, let pager, let page = currentPage, pager.viewControllers?.first === page, !pagerBusy() else { return }
        pager.setViewControllers([page], direction: .forward, animated: false)
    }

    override func willTurn() {
        selection.dismiss()
        detachLive()
        config.onTurn()
    }

    override func reachedBoundary(forward: Bool) {
        selection.dismiss()
        config.onBoundary(forward)
    }

    override func turnsSettled() { scheduleAttach() }

    override func arrived(at page: UIViewController) {
        guard let page = page as? WebPageController else { return }
        if page.chapter != chapter {
            chapter = page.chapter
            lastReported = nil
            config.onChapterTurn(page.chapter)
            keepNeighbours()
        }
        if livePage !== page { detachLive() }
        // Pictures run ahead of the turns: the pages after this one, and those across the chapter's ends.
        let count = lives[page.chapter]?.pageCount ?? 0
        for step in [1, 2, -1] where (0..<count).contains(page.index + step) {
            request(WebPageKey(chapter: page.chapter, page: page.index + step))
        }
        requestBoundaryPictures()
        dropFarPictures(around: page.key)
        scheduleAttach()
    }

    // MARK: Turns that wait for their page

    private enum Beside {
        case page(WebPageKey)
        /// Past either end of the book.
        case edge
        /// Not known until a chapter is laid out.
        case unknown
    }

    private func beside(forward: Bool) -> Beside {
        guard let page = currentPage as? WebPageController else { return .edge }
        guard let count = lives[page.chapter]?.pageCount else { return .unknown }
        if forward {
            if page.index + 1 < count { return .page(WebPageKey(chapter: page.chapter, page: page.index + 1)) }
            guard config.book.chapters.indices.contains(page.chapter + 1) else { return .edge }
            return .page(WebPageKey(chapter: page.chapter + 1, page: 0))
        }
        if page.index > 0 { return .page(WebPageKey(chapter: page.chapter, page: page.index - 1)) }
        guard page.chapter > 0 else { return .edge }
        guard let previous = lives[page.chapter - 1]?.pageCount else {
            _ = live(page.chapter - 1)
            return .unknown
        }
        return .page(WebPageKey(chapter: page.chapter - 1, page: previous - 1))
    }

    /// Whether the page a turn lands on can be shown; asks for its picture when it can't yet.
    private func turnIsReady(forward: Bool) -> Bool {
        switch beside(forward: forward) {
        case .edge: return true
        case .unknown: return false
        case .page(let key):
            if pictures[key] != nil { return true }
            request(key)
            return false
        }
    }

    /// A turn by tap or auto reading waits (briefly) for the picture of the page it lands on rather than showing an
    /// empty page: a chapter just opened, or turned through faster than its neighbour loads, doesn't have it yet.
    /// Swipes can't wait, the page is under the finger; theirs fills in when it arrives.
    override func turn(forward: Bool, tapping: Bool = false) {
        guard heldTurn == nil else {
            heldTurns = max(-3, min(3, heldTurns + (forward ? 1 : -1)))
            return
        }
        guard !turnIsReady(forward: forward) else {
            turnNow(forward: forward, tapping: tapping)
            return
        }
        heldTurn = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .milliseconds(1_200)
            while let self, !Task.isCancelled, ContinuousClock.now < deadline, !self.turnIsReady(forward: forward) {
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard let self, !Task.isCancelled else { return }
            self.heldTurn = nil
            self.turnNow(forward: forward, tapping: false)
            let more = self.heldTurns
            self.heldTurns = 0
            for _ in 0..<abs(more) { self.turn(forward: more > 0) }
        }
    }

    private func turnNow(forward: Bool, tapping: Bool) { super.turn(forward: forward, tapping: tapping) }

    private func cancelHeldTurns() {
        heldTurn?.cancel()
        heldTurn = nil
        heldTurns = 0
    }

    private func reportPosition(_ key: WebPageKey, count: Int) {
        guard key != lastReported, let web = lives[key.chapter] else { return }
        lastReported = key
        Task { @MainActor in
            guard let offset = await web.start(ofPage: key.page) else {
                if self.lastReported == key { self.lastReported = nil } // Reported once the page can say.
                return
            }
            guard self.lastReported == key else { return }
            self.anchor = offset
            self.config.onPosition(offset, Double(key.page + 1) / Double(count))
        }
    }

    // MARK: Events

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        touchBegan = CACurrentMediaTime()
        // The live page's text takes its own touches (its script reports taps); everywhere else is ours.
        guard let page = livePage, let web = lives[page.chapter], web.webView.superview !== stage else { return true }
        return !page.isTextArea(touch.location(in: page.view))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }

    @objc private func tappedOutsideText(_ gesture: UITapGestureRecognizer) {
        // A press held on a page whose web view isn't in it yet (a turn just landed) is a word being selected too
        // early, not a tap: nothing happens, rather than the toolbars appearing.
        guard gesture.state == .ended, CACurrentMediaTime() - touchBegan < 0.4 else { return }
        tapped(at: gesture.location(in: view), selected: false, in: livePage.flatMap { lives[$0.chapter] })
    }

    @objc private func pressedOutsideText(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, config.interactive, !config.lookingUp else { return }
        Task { @MainActor [weak self] in
            await self?.attaching?.value
            guard let self, gesture.state == .began || gesture.state == .changed || gesture.state == .ended,
                  let page = self.livePage, page === self.currentPage, let web = self.lives[page.chapter],
                  page.isTextArea(gesture.location(in: page.view)) else { return }
            web.selectWord(at: gesture.location(in: web.webView))
        }
    }

    private func handle(_ event: WebChapterEvent, from web: WebChapter) {
        switch event {
        case .ready:
            break
        case .tap(let point, let selected):
            tapped(at: web.webView.convert(point, to: view), selected: selected, in: web)
        case .doubleTap:
            blankTap.touchBegan()
        case .select:
            // The finger that selected may still rest on the page; that is not a turn.
            guard let page = livePage, page.chapter == web.number, !pagerBusy(tapping: true) else { web.clearSelection(); return }
            blankTap.cancel()
            if let value = event.selection(in: web.webView) { selection.changed(value) }
        case .deselect:
            if livePage?.chapter == web.number { selection.gone() }
        case .link(let url):
            // Under the card or the toolbars, and while pages turn, a link is a tap like any other.
            guard !config.lookingUp, config.interactive else {
                tapped(at: .zero, selected: false, in: web) // Closes them, wherever it landed.
                return
            }
            guard !pagerBusy(tapping: true) else { return }
            if let path = BookSchemeHandler.path(of: url) {
                config.onTapLink(path + (url.fragment.map { "#" + $0 } ?? ""))
            } else {
                config.onTapLink(url.absoluteString)
            }
        }
    }

    private func tapped(at point: CGPoint, selected: Bool, in web: WebChapter?) {
        let x = point.x / max(view.bounds.width, 1)
        let edge = x < 0.3 || x > 0.7
        if selected || config.lookingUp {
            // Like the toolbars, the card (or a selection on its way to one) masks the page: a tap only closes it.
            selection.dismiss()
            web?.clearSelection()
            config.onDeselect()
            return
        }
        guard config.interactive else { config.onTapBlank(); return }
        guard !pagerBusy(tapping: true) else {
            if edge { turn(forward: x > 0.7, tapping: true) }
            return
        }
        if edge {
            turn(forward: x > 0.7, tapping: true)
        } else {
            blankTap.run { [weak self] in self?.config.onTapBlank() }
        }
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
        selection.cancel()
        autoTurn?.task.cancel()
        autoTurn = nil
    }
}

/// One page: backdrop, chapter title, a picture of the page (or, on the page being read, the live web view over it),
/// progress and page number.
final class WebPageController: UIViewController {
    let key: WebPageKey
    var chapter: Int { key.chapter }
    var index: Int { key.page }
    private let title_: String
    private let chapterCount: Int
    let backdrop = BackdropView()
    private let header = UILabel()
    private let footer = UILabel()
    private let progress = UILabel()
    private let image = UIImageView()
    /// Clips a live web view (three pages wide) to this page.
    private let clip = UIView()
    var textFrame: () -> CGRect = { .zero }
    var footerFrame: () -> CGRect = { .zero }
    var picture: UIImage? {
        didSet { image.image = picture }
    }

    init(key: WebPageKey, title: String, chapterCount: Int, pageCount: Int?) {
        self.key = key
        title_ = title
        self.chapterCount = chapterCount
        super.init(nibName: nil, bundle: nil)
        if let pageCount { label(of: pageCount) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.addSubview(backdrop)
        image.contentMode = .topLeft
        image.isAccessibilityElement = true
        view.addSubview(image)
        clip.clipsToBounds = true
        view.addSubview(clip)
        for label in [header, footer, progress] {
            label.font = .systemFont(ofSize: 11)
            label.isAccessibilityElement = false
            view.addSubview(label)
        }
        footer.textAlignment = .right
        footer.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        progress.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        header.text = title_
        image.image = picture
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        backdrop.frame = view.bounds
        let frame = textFrame()
        image.frame = frame
        clip.frame = frame
        header.frame = CGRect(x: frame.minX, y: frame.minY - 26, width: frame.width, height: 16)
        footer.frame = footerFrame()
        progress.frame = footer.frame
    }

    /// Puts the live web view over the picture.
    func host(_ web: WebChapter, frame: CGRect, pageCount: Int) {
        loadViewIfNeeded()
        web.webView.frame = frame
        clip.addSubview(web.webView)
        label(of: pageCount)
    }

    /// Whether a point (in this page's view) is on the text, where the live web view takes touches.
    func isTextArea(_ point: CGPoint) -> Bool { clip.frame.contains(point) }

    func restyle(palette: ReaderPalette) {
        backdrop.palette = palette
        for label in [header, footer, progress] { label.textColor = palette.secondaryInk }
    }

    func label(of count: Int) {
        footer.text = "\(index + 1) / \(count)"
        let percent = Int(Double(index + 1) / Double(max(count, 1)) * 100)
        progress.text = String(localized: "第 \(chapter + 1)/\(max(chapterCount, 1)) 章 · 本章 \(percent)%")
        // For UI tests: "page 2/3 4/12" is page 4 of 12 in chapter 2 of 3.
        image.accessibilityIdentifier = "page \(chapter + 1)/\(max(chapterCount, 1)) \(index + 1)/\(count)"
    }
}

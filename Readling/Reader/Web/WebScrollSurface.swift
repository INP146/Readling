import SwiftUI
import UIKit
import WebKit

/// Scrolling reading of a book whose chapters are web pages (EPUB): the chapter scrolls in its web view; pulling on
/// past either end and letting go turns to the chapter beside it. The reader rebuilds this surface per chapter.
@MainActor
struct WebScrollSurface: UIViewControllerRepresentable {
    let book: WebBook
    var chapterIndex: Int
    var layout: ReaderLayout
    var palette: ReaderPalette
    var initialOffset: Int
    var jump: JumpRequest?
    var marks: [NSRange]
    var lookingUp: Bool
    var interactive: Bool
    /// Points per second while auto reading.
    var autoScrollSpeed: Double?
    var onPosition: (_ offset: Int, _ fraction: Double) -> Void
    var onTapBlank: () -> Void
    var onScroll: () -> Void
    var onLookup: (ReadingSelection) -> Void
    var onDeselect: () -> Void
    var onReachEnd: () -> Void
    var onTurnChapter: (_ forward: Bool) -> Void
    var onTapLink: (String) -> Void

    func makeUIViewController(context: Context) -> WebScrollController { WebScrollController(self) }

    func updateUIViewController(_ controller: WebScrollController, context: Context) { controller.update(self) }

    static func dismantleUIViewController(_ controller: WebScrollController, coordinator: ()) { controller.close() }
}

final class WebScrollController: UIViewController, UIGestureRecognizerDelegate {
    private var config: WebScrollSurface
    private var web: WebChapter?
    private var style: WebChapterStyle?
    private var lastJumpID: UUID?
    private var pendingJump: JumpRequest?
    private var opened = false
    private let blankTap = DeferredTap()
    private let selection = WebSelectionLookup()
    private var observation: NSKeyValueObservation?
    private var report: Task<Void, Never>?
    private var autoScroll: CADisplayLink?
    private var autoStart: CFTimeInterval = 0
    private var autoOrigin: CGFloat = 0
    /// Distance pulled past either end before letting go turns the chapter.
    private static let pull: CGFloat = 72

    init(_ config: WebScrollSurface) {
        self.config = config
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "reading-scroll"
        // Taps on the text reach us from the page's script; this one hears those in the margins beside it.
        let tap = UITapGestureRecognizer(target: self, action: #selector(tappedMargin(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
        selection.look = { [weak self] value in self?.config.onLookup(value) }
        selection.clear = { [weak self] in self?.config.onDeselect() }
        selection.unselect = { [weak self] in self?.web?.clearSelection() }
        view.addGestureRecognizer(selection.fingers)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in self.applyStyle() }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let webView = web?.webView else { return true }
        return !webView.bounds.contains(touch.location(in: webView))
    }

    @objc private func tappedMargin(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, let web else { return }
        handle(.tap(.zero, selected: false), from: web)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.window != nil, view.bounds.width > 1 else { return }
        if web == nil { open() }
        web?.webView.frame = textFrame
        applyStyle()
    }

    private var insets: UIEdgeInsets { view.window?.safeAreaInsets ?? view.safeAreaInsets }

    private var textFrame: CGRect {
        let margin = CGFloat(config.layout.margin)
        return CGRect(x: insets.left + margin, y: 0, width: max(1, view.bounds.width - insets.left - insets.right - margin * 2),
                      height: view.bounds.height)
    }

    private var topInset: CGFloat { insets.top + 28 }

    private func open() {
        let web = WebChapter(number: config.chapterIndex, book: config.book, frame: textFrame)
        web.webView.alpha = 0
        web.webView.scrollView.bounces = true
        web.webView.scrollView.alwaysBounceVertical = true
        web.webView.scrollView.decelerationRate = .normal
        web.webView.accessibilityIdentifier = "chapter \(config.chapterIndex + 1)"
        web.onEvent = { [weak self] web, event in self?.handle(event, from: web) }
        web.setSelectable(config.interactive)
        web.webView.tintColor = config.palette.accent
        view.addSubview(web.webView)
        self.web = web
        applyStyle()
        web.whenLaidOut { [weak self] in
            Task { @MainActor in
                guard let self, let web = self.web else { return }
                await web.scroll(to: self.config.initialOffset, inset: self.topInset)
                web.mark("readling-learning", self.config.marks)
                self.opened = true
                UIView.animate(withDuration: 0.15) { web.webView.alpha = 1 }
                self.observe()
                if self.pendingJump != nil { self.runPendingJump() }
                self.reportSoon()
            }
        }
        web.webView.scrollView.panGestureRecognizer.addTarget(self, action: #selector(panned(_:)))
    }

    private func applyStyle() {
        guard let web else { return }
        let traits = view.traitCollection
        let theme = traits.userInterfaceStyle == .dark ? config.palette.night : config.palette.day
        let style = WebChapterStyle(layout: config.layout, ink: config.palette.ink.resolvedColor(with: traits).cssColor,
                                    accent: config.palette.accent.resolvedColor(with: traits).cssColor, isDark: theme.isDark, paged: false,
                                    topInset: topInset, bottomInset: insets.bottom + 120)
        guard style != self.style else { return }
        let relayout = self.style != nil && opened
        self.style = style
        web.apply(style)
        if relayout {
            // Keep the line at the top where it was.
            let keep = Task { await web.offsetAtTop(inset: topInset) }
            web.whenLaidOut {
                Task { @MainActor in await web.scroll(to: await keep.value, inset: self.topInset) }
            }
        }
    }

    func update(_ value: WebScrollSurface) {
        let old = config
        config = value
        if old.lookingUp && !value.lookingUp { selection.cardClosed() }
        if old.interactive != value.interactive { web?.setSelectable(value.interactive) }
        if old.marks != value.marks, opened { web?.mark("readling-learning", value.marks) }
        if let jump = value.jump, jump.id != lastJumpID {
            lastJumpID = jump.id
            pendingJump = jump
            if opened { runPendingJump() }
        }
        if old.layout != value.layout || old.palette != value.palette { applyStyle() }
        if value.autoScrollSpeed != old.autoScrollSpeed { restartAutoScroll() }
    }

    func close() {
        stopAutoScroll()
        selection.cancel()
        observation = nil
        report?.cancel()
        web?.close()
        web = nil
    }

    private func runPendingJump() {
        guard let jump = pendingJump, let web else { return }
        pendingJump = nil
        Task { @MainActor in
            await web.scroll(to: jump.offset, inset: topInset)
            if jump.highlight {
                let words = ReadingSurface.englishWordRanges(in: config.book.chapters[config.chapterIndex].text)
                web.flash(words.first { NSLocationInRange(jump.offset, $0) } ?? NSRange(location: jump.offset, length: 1))
            }
            reportSoon()
        }
    }

    // MARK: Position

    private func observe() {
        observation = web?.webView.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.reportSoon() }
        }
    }

    private func reportSoon() {
        report?.cancel()
        report = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled, let web = self.web else { return }
            let scroll = web.webView.scrollView
            let offset = await web.offsetAtTop(inset: self.topInset)
            guard !Task.isCancelled else { return }
            let seen = (scroll.contentOffset.y + scroll.bounds.height) / max(scroll.contentSize.height, 1)
            self.config.onPosition(offset, min(max(Double(seen), 0), 1))
        }
    }

    // MARK: Gestures

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        guard let scroll = web?.webView.scrollView else { return }
        switch gesture.state {
        case .began:
            selection.dismiss()
            config.onScroll()
            stopAutoScrollForTouch()
        case .ended:
            let bottom = max(0, scroll.contentSize.height - scroll.bounds.height)
            if scroll.contentOffset.y > bottom + Self.pull {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                config.onTurnChapter(true)
            } else if scroll.contentOffset.y < -Self.pull {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                config.onTurnChapter(false)
            }
        default:
            break
        }
    }

    private func handle(_ event: WebChapterEvent, from web: WebChapter) {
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
            if let path = BookSchemeHandler.path(of: url) {
                config.onTapLink(path + (url.fragment.map { "#" + $0 } ?? ""))
            } else {
                config.onTapLink(url.absoluteString)
            }
        }
    }

    // MARK: Auto reading

    private func restartAutoScroll() {
        stopAutoScroll()
        guard config.autoScrollSpeed != nil, let scroll = web?.webView.scrollView else { return }
        autoStart = CACurrentMediaTime()
        autoOrigin = scroll.contentOffset.y
        let link = CADisplayLink(target: self, selector: #selector(autoStep))
        link.add(to: .main, forMode: .common)
        autoScroll = link
    }

    @objc private func autoStep() {
        guard let speed = config.autoScrollSpeed, let scroll = web?.webView.scrollView else { return }
        let bottom = max(0, scroll.contentSize.height - scroll.bounds.height)
        let y = autoOrigin + CGFloat(speed * (CACurrentMediaTime() - autoStart))
        if y >= bottom {
            scroll.contentOffset.y = bottom
            stopAutoScroll()
            config.onReachEnd()
        } else {
            scroll.contentOffset.y = y
        }
    }

    /// A finger takes over; auto reading picks up again from where it lets go.
    private func stopAutoScrollForTouch() {
        guard autoScroll != nil else { return }
        stopAutoScroll()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.restartAutoScroll()
        }
    }

    private func stopAutoScroll() {
        autoScroll?.invalidate()
        autoScroll = nil
    }
}

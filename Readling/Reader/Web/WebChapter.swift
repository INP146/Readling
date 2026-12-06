import UIKit
import UniformTypeIdentifiers
import WebKit

/// Serves open books to the reader's web views under `readling-book://book/<book>/<path in the EPUB>`: chapter
/// documents written out from their trees as XHTML (`PackageFiles.page`, the same tree their text was counted in),
/// every other file as its stored bytes. Nothing outside a book, nothing encrypted, nothing from the network.
/// One host for every book, so a web view passed from book to book stays on one site (and in one process).
final class BookSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "readling-book"
    static let host = "book"

    private struct Shelf {
        var files: PackageFiles
        var encrypted: Set<String>
    }

    private var books: [String: Shelf] = [:]
    private var tasks = Set<ObjectIdentifier>()
    /// Documents written out recently, by book and path; a chapter read again is asked for again.
    private var documents: [String: Data] = [:]
    private var documentOrder: [String] = []

    func add(_ book: String, files: PackageFiles, encrypted: Set<String>) {
        books[book] = Shelf(files: files, encrypted: encrypted)
    }

    func remove(_ book: String) {
        books[book] = nil
        documentOrder.removeAll { $0.hasPrefix(book + "/") }
        documents = documents.filter { !$0.key.hasPrefix(book + "/") }
    }

    static func url(book: String, path: String, fragment: String? = nil) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.path = "/" + book + "/" + path
        components.fragment = fragment
        return components.url!
    }

    /// The book a URL of ours points into, and the path inside it.
    static func place(of url: URL) -> (book: String, path: String)? {
        guard url.scheme == scheme, url.host == host else { return nil }
        let parts = url.path.drop { $0 == "/" }.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].isEmpty else { return nil }
        return (String(parts[0]), String(parts[1]))
    }

    /// The path inside its book a URL of ours points at.
    static func path(of url: URL) -> String? { place(of: url)?.path }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        tasks.insert(id)
        guard let url = task.request.url, let place = Self.place(of: url), let shelf = books[place.book],
              !shelf.encrypted.contains(place.path), shelf.files.entry(place.path) != nil else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            tasks.remove(id)
            return
        }
        let key = place.book + "/" + place.path
        let cached = documents[key]
        let files = shelf.files
        let path = place.path
        Task { @MainActor in
            let result: (Data, String)? = if let cached {
                (cached, "application/xhtml+xml")
            } else {
                await Task.detached(priority: .userInitiated) { Self.load(path, from: files) }.value
            }
            guard self.tasks.remove(id) != nil else { return } // Stopped meanwhile.
            guard let (data, type) = result else {
                task.didFailWithError(URLError(.cannotDecodeContentData))
                return
            }
            if type == "application/xhtml+xml" { self.remember(key, data) }
            task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: data.count,
                                        textEncodingName: type.hasPrefix("application/xhtml") || type.hasPrefix("text/") ? "utf-8" : nil))
            task.didReceive(data)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        tasks.remove(ObjectIdentifier(task))
    }

    private func remember(_ key: String, _ data: Data) {
        documents[key] = data
        documentOrder.removeAll { $0 == key }
        documentOrder.append(key)
        while documentOrder.count > 6 { documents[documentOrder.removeFirst()] = nil }
    }

    /// A chapter document is only ever served as its tree written out, the text its offsets were counted in. One
    /// that can't be read into a tree fails to load: its bytes are not passed off as XHTML.
    nonisolated private static func load(_ path: String, from files: PackageFiles) -> (Data, String)? {
        let ext = (path as NSString).pathExtension.lowercased()
        if files.entry(path)?.isDocument == true || ["xhtml", "html", "htm", "xht"].contains(ext) {
            guard let page = try? files.page(path) else { return nil }
            return (XMLTree.serialize(page), "application/xhtml+xml")
        }
        guard let data = try? files.data(path, 64 * 1_024 * 1_024) else { return nil }
        let type = UTType(filenameExtension: ext)?.preferredMIMEType ?? (ext == "css" ? "text/css" : "application/octet-stream")
        return (data, type)
    }
}

/// What a page told the app.
enum WebChapterEvent {
    case ready
    case tap(CGPoint, selected: Bool)
    /// The second tap of a double tap, which selects the word under it.
    case doubleTap
    case select(text: String, sentence: String, offset: Int, length: Int, rect: CGRect)
    case deselect
    case link(URL)
}

extension WebChapterEvent {
    /// What a `select` reports, as the reader looks it up; `view` is the web view its rectangle is in.
    func selection(in view: UIView) -> ReadingSelection? {
        guard case .select(let text, let sentence, let offset, let length, let rect) = self, !text.isEmpty else { return nil }
        return ReadingSelection(text: text, sentence: sentence.isEmpty ? text : sentence, offset: offset, length: length,
                                anchor: view.convert(rect, to: nil))
    }
}

/// An open book as its web views see it: its chapters, and its files served while it is open.
@MainActor
final class WebBook {
    let chapters: [ReaderChapter]
    /// The book's name in its URLs; new each time it is opened.
    let id = UUID().uuidString.lowercased()

    init(chapters: [ReaderChapter], files: PackageFiles, encrypted: Set<String>) {
        self.chapters = chapters
        WebViewPool.shared.handler.add(id, files: files, encrypted: encrypted)
        WebViewPool.shared.prewarm(3)
    }

    deinit {
        let id = id
        Task { @MainActor in WebViewPool.shared.closed(book: id) }
    }

    func url(for path: String) -> URL { BookSchemeHandler.url(book: id, path: path) }
}

extension WebViewPool {
    /// The reader's settings override what the book sets for them (as ReadiumCSS's user settings do); the rest of the
    /// book's styling stays. Paged chapters are laid out in columns one page wide, which only works while the columns
    /// are the page's own overflow: whatever a book sets on `html` or `body` that would clip them, take them out of
    /// the flow or lay them out some other way (`body { overflow-x: hidden }` made every chapter one page) is reset.
    static let style = """
    :root { --rl-ink: #292D28; --rl-accent: #08785E; --rl-font: ui-serif; --rl-size: 20px; --rl-line: 1.32; --rl-para: 0.75em;
            --rl-top: 0px; --rl-bottom: 0px; --rl-left: 0px; --rl-right: 0px; --rl-page: 100vw; }
    html { -webkit-text-size-adjust: 100% !important; font-size: var(--rl-size) !important; background: transparent !important;
           -webkit-tap-highlight-color: transparent; }
    body { font-family: var(--rl-font) !important; font-size: 1rem !important; line-height: var(--rl-line) !important;
           color: var(--rl-ink) !important; background: transparent !important; overflow-wrap: break-word;
           -webkit-touch-callout: none; text-align: start; }
    body :not(code):not(pre):not(kbd):not(samp):not(tt):not(math):not(math *) { font-family: inherit !important; }
    body, body * { overflow-wrap: anywhere !important; max-width: 100%; }
    body { -webkit-hyphens: auto; hyphens: auto; }
    p, li, dd, dt, blockquote, div, td, th { line-height: inherit !important; }
    p { margin-top: 0 !important; margin-bottom: var(--rl-para) !important; }
    a, a * { color: var(--rl-accent) !important; text-decoration: none !important; }
    html.readling-dark body *:not(a):not(a *) { color: inherit !important; background-color: transparent !important; border-color: currentColor !important; }
    img, svg, video, canvas { max-width: 100% !important; height: auto; }
    pre { white-space: pre-wrap !important; }
    ::highlight(readling-learning) { text-decoration: underline dotted var(--rl-accent) 1.5px; text-underline-offset: 4px; }
    ::highlight(readling-flash) { background-color: color-mix(in srgb, var(--rl-accent) 32%, transparent); }
    html.readling-locked, html.readling-locked * { -webkit-user-select: none !important; user-select: none !important; }
    html.readling-paged, html.readling-scroll { width: auto !important; min-width: 0 !important; max-width: none !important;
        position: static !important; float: none !important; display: block !important; columns: auto !important;
        transform: none !important; }
    html.readling-paged body, html.readling-scroll body { overflow: visible !important; width: auto !important; min-width: 0 !important;
        max-width: none !important; min-height: 0 !important; max-height: none !important; position: static !important;
        float: none !important; display: block !important; column-count: auto !important; transform: none !important;
        contain: none !important; }
    html.readling-paged { height: 100vh !important; overflow: hidden !important; margin: 0 !important; padding: 0 !important; }
    html.readling-paged body { height: 100vh !important; margin: 0 !important; padding: 0 var(--rl-page) !important;
                               box-sizing: border-box !important; column-width: var(--rl-page) !important; column-gap: 0 !important;
                               column-fill: auto !important; }
    html.readling-paged body::after { content: ''; display: block; height: 1px; break-before: column; }
    html.readling-paged img, html.readling-paged svg, html.readling-paged video, html.readling-paged table, html.readling-paged figure {
        max-height: 100vh !important; break-inside: avoid; object-fit: contain; }
    html.readling-scroll { height: auto !important; overflow-x: hidden !important; overflow-y: visible !important;
                           margin: 0 !important; padding: 0 !important; }
    html.readling-scroll body { height: auto !important; margin: 0 !important; padding: var(--rl-top) var(--rl-right) var(--rl-bottom) var(--rl-left) !important;
                                box-sizing: border-box !important; column-width: auto !important; }
    """
}


/// How a chapter page is laid out and coloured; changing it re-lays out the pages.
struct WebChapterStyle: Equatable {
    var layout: ReaderLayout
    /// CSS colours: plain values, so equal styles compare equal and nothing is laid out again for nothing.
    var ink: String
    var accent: String
    var isDark: Bool
    var paged: Bool
    /// Paged: the width of one page; the web view is three pages wide (see `readling.js`).
    var pageWidth: CGFloat = 0
    /// Scroll mode: room left around the chapter. The web view fills the screen, so a finger in the margins scrolls
    /// too; the margins are the page's own padding.
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    var leftInset: CGFloat = 0
    var rightInset: CGFloat = 0

    var settings: [String: Any] {
        let size = ReaderTypography.pointSize(layout.fontSize)
        let font: String = switch layout.typeface {
        case .newYork: "ui-serif, 'New York', Georgia, serif"
        case .system: "-apple-system, system-ui, sans-serif"
        case .georgia: "Georgia, ui-serif, serif"
        case .palatino: "Palatino, 'Palatino Linotype', ui-serif, serif"
        case .baskerville: "Baskerville, ui-serif, serif"
        case .charter: "Charter, ui-serif, serif"
        case .times: "'Times New Roman', Times, ui-serif, serif"
        }
        return [
            "paged": paged,
            "pageWidth": pageWidth,
            "dark": isDark,
            "variables": [
                "--rl-ink": ink, "--rl-accent": accent, "--rl-font": font,
                "--rl-size": "\(size)px", "--rl-line": "\(layout.lineSpacing)", "--rl-para": "\(layout.paragraphSpacing)em",
                "--rl-top": "\(topInset)px", "--rl-bottom": "\(bottomInset)px",
                "--rl-left": "\(leftInset)px", "--rl-right": "\(rightInset)px",
                "--rl-page": paged && pageWidth > 0 ? "\(pageWidth)px" : "100vw",
            ],
        ]
    }
}

extension UIColor {
    var cssColor: String {
        var (r, g, b, a) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0))
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return "rgba(\(Int(r * 255)), \(Int(g * 255)), \(Int(b * 255)), \(a))"
    }
}

/// One chapter loaded in a web view, which it borrows from the pool. Paged and scrolling reading both keep one for
/// the chapter being read and one for the chapter either side of it.
@MainActor
final class WebChapter {
    let number: Int
    let webView: WKWebView
    private let book: WebBook
    private let pool = WebViewPool.shared
    private let source: String?
    private(set) var isReady = false
    private var closed = false
    /// Pages at the current style; 1 in scroll mode.
    private(set) var pageCount: Int?
    private(set) var shownPage: Int?
    private var style: WebChapterStyle?
    private var styleSerial = 0
    private var selectable = true
    /// Told whether the chapter was laid out (true) or closed before it was (false).
    private var waiting: [(Bool) -> Void] = []
    /// Forms of the words still being learned. They are underlined as the chapter is laid out; after a change,
    /// `markLearning` underlines them anew.
    var learningForms: Set<String> = []
    /// The chapter's words as the page shows them (`readling.js`, `words`), once asked for.
    private var words: [NSRange]?
    var onEvent: ((WebChapter, WebChapterEvent) -> Void)?
    /// Called each time the chapter has been laid out: when it loads, when its style changes, and when it has
    /// loaded again after its web content process ended.
    var onLaidOut: ((WebChapter) -> Void)?
    /// Called when the chapter's web content process has ended and it is loading again (`contentProcessEnded`):
    /// the page shows nothing, and knows no places, until it is laid out again.
    var onReload: ((WebChapter) -> Void)?

    init(number: Int, book: WebBook, frame: CGRect) {
        self.number = number
        self.book = book
        source = book.chapters[number].source
        webView = pool.take(frame: frame)
        pool.register(self)
        if let source { webView.load(URLRequest(url: book.url(for: source))) }
    }

    /// Gives the web view back; nothing more happens with this chapter.
    func close() {
        guard !closed else { return }
        closed = true
        // Whoever waits for the layout is told it won't come: an awaited continuation must be resumed.
        let waiting = self.waiting
        self.waiting = []
        waiting.forEach { $0(false) }
        onEvent = nil
        onLaidOut = nil
        onReload = nil
        pool.unregister(self)
        pool.give(webView)
    }

    /// The web content process ended (`WebViewPool`): the chapter loads again, and once ready is laid out at its
    /// style again, as when it first loaded. Until then the script can't be asked anything.
    func contentProcessEnded() {
        guard !closed, let source else { return }
        isReady = false
        pageCount = nil
        shownPage = nil
        words = nil
        styleSerial += 1 // A layout asked of the ended page won't be reported.
        webView.load(URLRequest(url: book.url(for: source)))
        onReload?(self)
    }

    /// Whether a page that says it is ready is this chapter's: a web view passed on may still report its last page.
    func isPage(_ url: URL?) -> Bool {
        guard let url, let place = BookSchemeHandler.place(of: url) else { return false }
        return place.book == book.id && place.path == source
    }

    func receive(_ event: WebChapterEvent) {
        guard !closed else { return }
        if case .ready = event {
            isReady = true
            if !selectable { Task { _ = await call("readling.setSelectable(false)") } }
            if let style { apply(style, force: true) }
        }
        onEvent?(self, event)
    }

    /// Runs the reader's script in the page and returns its (awaited) result; nil once closed, and while the page
    /// isn't ready: before it has loaded, or after its process ended.
    private func call(_ body: String, _ arguments: [String: Any] = [:]) async -> Any? {
        guard !closed, isReady else { return nil }
        return await pool.call(webView, body, arguments)
    }

    /// Calls back once laid out at the current style; never, if the chapter is closed first.
    func whenLaidOut(_ action: @escaping () -> Void) {
        if pageCount != nil { action() } else if !closed { waiting.append { if $0 { action() } } }
    }

    /// Returns once laid out at the current style (true), or once closed (false).
    func laidOut() async -> Bool {
        if pageCount != nil { return true }
        if closed { return false }
        return await withCheckedContinuation { continuation in waiting.append { continuation.resume(returning: $0) } }
    }

    /// Lays the chapter out anew; pages and positions change.
    func apply(_ style: WebChapterStyle, force: Bool = false) {
        guard !closed, force || style != self.style else { return }
        self.style = style
        pageCount = nil
        shownPage = nil
        webView.scrollView.isScrollEnabled = !style.paged
        webView.scrollView.showsVerticalScrollIndicator = !style.paged
        webView.scrollView.showsHorizontalScrollIndicator = false
        guard isReady else { return }
        styleSerial += 1
        let serial = styleSerial
        Task {
            let count = await call("return await readling.configure(settings)", ["settings": style.settings]) as? Int ?? 1
            guard serial == self.styleSerial, !self.closed else { return }
            // Underlined before anyone is told: pictures of the pages are taken from here on.
            if !self.learningForms.isEmpty {
                await self.markLearning(laidOut: true)
                guard serial == self.styleSerial, !self.closed else { return }
            }
            self.pageCount = max(1, count)
            let waiting = self.waiting
            self.waiting = []
            waiting.forEach { $0(true) }
            self.onLaidOut?(self)
        }
    }

    /// Scrolls to a page; returns once it's painted.
    func show(page: Int) async {
        guard shownPage != page else { return }
        _ = await call("return await readling.showPage(page)", ["page": page])
        shownPage = page
    }

    /// Places are nil when the page couldn't say (it isn't ready, or its process ended meanwhile): never a made-up
    /// one, which would be saved as where reading is.
    func page(of offset: Int) async -> Int? {
        await call("return readling.pageOf(offset)", ["offset": offset]) as? Int
    }

    func start(ofPage page: Int) async -> Int? {
        await call("return readling.pageStart(page)", ["page": page]) as? Int
    }

    func offsetAtTop(inset: CGFloat) async -> Int? {
        await call("return readling.offsetAtTop(inset)", ["inset": inset]) as? Int
    }

    func scroll(to offset: Int, inset: CGFloat) async {
        _ = await call("readling.scrollToOffset(offset, inset)", ["offset": offset, "inset": inset])
    }

    /// Scroll mode: the chapter's last screen.
    func scrollToEnd() async {
        _ = await call("readling.scrollToEnd()")
    }

    /// Underlines the words being learned (`learningForms`) and returns once the page has them. The words are the
    /// page's own, found as it lays them out: the chapter's text alone doesn't tell where one block's last word
    /// ends and the next block's first begins (docs/epub-webview-design.md, section 2).
    func markLearning() async {
        await markLearning(laidOut: pageCount != nil)
    }

    private func markLearning(laidOut: Bool) async {
        guard laidOut, !closed else { return } // Not laid out yet: marked when it is.
        let forms = learningForms
        var ranges: [NSRange] = []
        if !forms.isEmpty {
            if words == nil { words = await pageWords() }
            guard forms == learningForms else { return } // Changed meanwhile; the later call marks.
            ranges = ReaderTextTools.markedRanges(in: book.chapters[number].text, words: words ?? [], forms: forms)
        }
        _ = await call("readling.mark(name, spans)", ["name": "readling-learning", "spans": ranges.map { [$0.location, $0.length] }])
    }

    /// The chapter's words as the page shows them; nil when the page couldn't say.
    func pageWords() async -> [NSRange]? {
        guard let found = await call("return readling.words()") as? [String: Any],
              let offsets = found["offsets"] as? [NSNumber], let lengths = found["lengths"] as? [NSNumber],
              offsets.count == lengths.count else { return nil }
        let length = (book.chapters[number].text as NSString).length
        return zip(offsets, lengths).map { NSRange(location: $0.intValue, length: $1.intValue) }.filter { NSMaxRange($0) <= length }
    }

    /// Flashes the word the page shows at an offset, as after a jump to it.
    func flashWord(at offset: Int) {
        Task { _ = await call("readling.flash(offset, 0)", ["offset": offset]) }
    }

    /// Whether words can be selected; changing it doesn't lay the page out again.
    func setSelectable(_ selectable: Bool) {
        guard selectable != self.selectable else { return }
        self.selectable = selectable
        guard isReady else { return }
        Task { _ = await call("readling.setSelectable(value)", ["value": selectable]) }
    }

    /// Selects the word at a point of the web view, which is then reported as any selection is.
    func selectWord(at point: CGPoint) {
        Task { _ = await call("readling.selectWordAt(x, y)", ["x": point.x, "y": point.y]) }
    }

    func clearSelection() {
        Task { _ = await call("readling.clearSelection()") }
    }

    /// A picture of the page shown in the middle third (`side` 0), or of its neighbour on either side (−1, +1), as
    /// WebKit painted it. Paged web views are three pages wide for this.
    func snapshot(side: Int) async -> UIImage? {
        guard !closed else { return nil }
        let width = webView.bounds.width / 3
        let configuration = WKSnapshotConfiguration()
        configuration.rect = CGRect(x: CGFloat(side + 1) * width, y: 0, width: width, height: webView.bounds.height)
        configuration.afterScreenUpdates = true
        return try? await webView.takeSnapshot(configuration: configuration)
    }

    /// The page's text as the script counts it; for tests.
    func documentText() async -> String? {
        await call("return readling.domText()") as? String
    }
}

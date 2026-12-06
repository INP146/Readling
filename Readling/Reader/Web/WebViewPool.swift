import UIKit
import WebKit

/// The reader's web views, shared by every book and passed from chapter to chapter.
///
/// Each WKWebView is a web content process, and starting one costs most of a second; a chapter loaded into a view that
/// already has its process takes a fraction of that. So the views are made once, one of them before any book is opened,
/// and a chapter that is let go of hands its view to the next one. They share one configuration: the document server
/// (`BookSchemeHandler`), the reader's script and style, and where the pages' messages go. A book's own scripts never
/// run, and nothing is loaded from the network.
@MainActor
final class WebViewPool: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let shared = WebViewPool()

    let handler = BookSchemeHandler()
    private let world = WKContentWorld.world(name: "readling")
    private let configuration = WKWebViewConfiguration()
    private var idle: [WKWebView] = []
    private var chapters: [ObjectIdentifier: WebChapter] = [:]
    private var rules: Task<Void, Never>?
    /// Views kept waiting while a book is open (the page being read and a chapter either side), and after it closes.
    private static let kept = 3
    private static let keptWithoutBook = 1

    private override init() {
        super.init()
        configuration.setURLSchemeHandler(handler, forURLScheme: BookSchemeHandler.scheme)
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.dataDetectorTypes = []
        configuration.suppressesIncrementalRendering = true
        let content = configuration.userContentController
        content.addUserScript(WKUserScript(source: Self.styleScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
        content.addUserScript(WKUserScript(source: Self.readerScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
        content.add(WeakScriptHandler(self), contentWorld: world, name: "readling")
    }

    /// Resolves once nothing but books can be loaded: a book's stylesheet or picture on the web is never fetched.
    /// Books wait for this before their first page.
    func ready() async {
        if rules == nil {
            rules = Task {
                let source = #"[{"trigger": {"url-filter": ".*"}, "action": {"type": "block"}}, "#
                    + #"{"trigger": {"url-filter": "^readling-book:"}, "action": {"type": "ignore-previous-rules"}}]"#
                let list = try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "readling-offline-books",
                                                                                               encodedContentRuleList: source)
                if let list { self.configuration.userContentController.add(list) }
            }
        }
        await rules?.value
    }

    /// Starts web views and their processes ahead of the chapters that will want them: one before any book is
    /// opened, and the rest of a book's three once it is.
    func prewarm(_ count: Int = 1) {
        Task {
            await ready()
            while idle.count + chapters.count < min(count, Self.kept) {
                let view = make()
                rest(view)
                idle.append(view)
            }
        }
    }

    private func make() -> WKWebView {
        let view = ReaderWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.allowsLinkPreview = false
        view.navigationDelegate = self
        #if DEBUG
        view.isInspectable = true
        #endif
        return view
    }

    /// An empty page of the books' site: the view's process stays, its last chapter doesn't.
    private func rest(_ view: WKWebView) {
        view.loadHTMLString("<html xmlns=\"http://www.w3.org/1999/xhtml\"><body></body></html>",
                            baseURL: URL(string: "\(BookSchemeHandler.scheme)://\(BookSchemeHandler.host)/"))
    }

    /// A web view for a chapter, as a new one would be.
    func take(frame: CGRect) -> WKWebView {
        let view = idle.popLast() ?? make()
        view.frame = frame
        view.alpha = 1
        view.isUserInteractionEnabled = true
        view.accessibilityIdentifier = nil
        view.accessibilityElementsHidden = false
        view.scrollView.bounces = false
        view.scrollView.alwaysBounceVertical = false
        view.scrollView.isScrollEnabled = true
        view.scrollView.decelerationRate = .normal
        return view
    }

    func give(_ view: WKWebView) {
        view.stopLoading()
        view.removeFromSuperview()
        guard idle.count < Self.kept else { return }
        rest(view)
        idle.append(view)
    }

    /// A book was closed: its files are no longer served, and one view is enough to wait for the next.
    func closed(book: String) {
        handler.remove(book)
        if chapters.isEmpty, idle.count > Self.keptWithoutBook { idle.removeLast(idle.count - Self.keptWithoutBook) }
    }

    /// The system ends web content processes when memory runs short, and those of an app long in the background.
    /// The view shows nothing until it loads again: a chapter loads itself again, an idle view its empty page.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let chapter = chapters[ObjectIdentifier(webView)] {
            chapter.contentProcessEnded()
        } else if idle.contains(webView) {
            rest(webView)
        }
    }

    func register(_ chapter: WebChapter) { chapters[ObjectIdentifier(chapter.webView)] = chapter }
    func unregister(_ chapter: WebChapter) { chapters[ObjectIdentifier(chapter.webView)] = nil }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let view = message.webView, let chapter = chapters[ObjectIdentifier(view)],
              let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        func number(_ key: String) -> Double { (body[key] as? NSNumber)?.doubleValue ?? 0 }
        switch type {
        case "ready":
            // The view may still be reporting the page it showed for its last chapter.
            if chapter.isPage((body["href"] as? String).flatMap(URL.init(string:))) { chapter.receive(.ready) }
        case "tap":
            chapter.receive(.tap(CGPoint(x: number("x"), y: number("y")), selected: body["selected"] as? Bool ?? false))
        case "select":
            let rect = (body["rect"] as? [NSNumber])?.map(\.doubleValue) ?? []
            chapter.receive(.select(text: body["text"] as? String ?? "", sentence: body["sentence"] as? String ?? "",
                                    offset: Int(number("offset")), length: Int(number("length")),
                                    rect: rect.count == 4 ? CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3]) : .zero))
        case "deselect":
            chapter.receive(.deselect)
        case "doubletap":
            chapter.receive(.doubleTap)
        case "link":
            if let href = body["href"] as? String, let url = URL(string: href) { chapter.receive(.link(url)) }
        default:
            break
        }
    }

    /// Runs the reader's script function in its world and returns its (awaited) result.
    func call(_ view: WKWebView, _ body: String, _ arguments: [String: Any] = [:]) async -> Any? {
        try? await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: world)
    }

    // MARK: Script and style

    private static let readerScript: String = {
        guard let url = Bundle.main.url(forResource: "readling", withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return source
    }()

    private static let styleScript: String = {
        let literal = (try? JSONSerialization.data(withJSONObject: [style], options: [])).map { String(decoding: $0, as: UTF8.self) } ?? "[\"\"]"
        return """
        (() => {
          const style = document.createElement('style');
          style.id = 'readling-style';
          style.textContent = \(literal)[0];
          (document.head || document.documentElement).appendChild(style);
          let meta = document.querySelector('meta[name=viewport]');
          if (!meta) { meta = document.createElement('meta'); meta.name = 'viewport'; (document.head || document.documentElement).appendChild(meta); }
          meta.setAttribute('content', 'width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no');
        })();
        """
    }()
}

/// Selecting is looking up, and the lookup card has what the system's edit menu would offer (as for text pages):
/// the menu has nothing to show, so it doesn't appear.
private final class ReaderWebView: WKWebView {
    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .context else { return }
        for menu in [UIMenu.Identifier.standardEdit, .lookup, .share, .replace, .learn, .speech, .textStyle, .spelling, .substitutions,
                     .transformations, .autoFill, .format, .edit, .find] {
            builder.remove(menu: menu)
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }
}

private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

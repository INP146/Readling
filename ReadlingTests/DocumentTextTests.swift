import Foundation
import Testing
import WebKit
@testable import Readling

private final class DocumentTextMarker: NSObject {}

/// A chapter's text is counted twice: by `DocumentText` when the book is built, and by the reader's script in the
/// page the web view shows. Every stored offset depends on the two agreeing exactly.
@MainActor
struct DocumentTextTests {
    private func fixture(_ name: String) throws -> URL {
        let bundle = Bundle(for: DocumentTextMarker.self)
        return try #require(bundle.url(forResource: name, withExtension: "epub")
                            ?? bundle.url(forResource: name, withExtension: "epub", subdirectory: "Fixtures"))
    }

    @Test(arguments: ["alice", "formulas"])
    func scriptCountsTheSameTextAsTheBuild(_ name: String) async throws {
        let staging = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let imported = try BookImporter.load(url: fixture(name), staging: staging)
        #expect(imported.content.format == .web)
        await WebViewPool.shared.ready()
        let book = WebBook(chapters: imported.content.chapters, files: PackageFiles(directory: BookDirectory(url: staging), package: imported.package),
                           encrypted: [])
        for (number, chapter) in imported.content.chapters.enumerated() {
            let page = WebChapter(number: number, book: book, frame: CGRect(x: 0, y: 0, width: 390, height: 700))
            var ready = false
            page.onEvent = { _, event in if case .ready = event { ready = true } }
            for _ in 0..<200 where !ready { try await Task.sleep(for: .milliseconds(50)) }
            #expect(ready, "\(chapter.id) never became ready")
            let text = await page.documentText()
            #expect(text == chapter.text, "\(chapter.id): script \(text?.utf16.count ?? -1) vs build \(chapter.text.utf16.count)")
            page.close()
        }
    }

    /// Tag soup is read leniently into a tree, and the page is that tree written out.
    @Test func lenientDocumentsAreServedAsTheirTree() async throws {
        let html = "<html><head><title>T</title></head><body><p>One &amp; <b>two<p>Three<br>four</i> five <o:p>x</o:p><script>if (a < b) {}</script></body>"
        let tree = try LenientHTML.tree(html)
        let data = XMLTree.serialize(XMLDocumentFile(doctype: nil, root: tree))
        // Well-formed, so WebKit's XML parser builds the same tree.
        let reparsed = try XMLTree.parse(data)
        #expect(DocumentText.extract(reparsed).text == DocumentText.extract(tree).text)
        #expect(DocumentText.extract(tree).text == "One & twoThreefour five x")
    }

    /// The tree is the one a browser builds from the same tag soup: what HTML ends without a closing tag is ended.
    @Test func tagSoupNestsAsTheHTMLStandardSays() throws {
        let tree = try LenientHTML.tree("<body><p>One <i>two<p>Three<ul><li>a<li>b</ul><table><tr><td>x<td>y<tr><td>z</table>")
        let body = DocumentText.root(of: tree)
        #expect(body.children.map(\.name) == ["p", "p", "ul", "table"])
        #expect(body.descendants("ul").first?.children.map(\.name) == ["li", "li"])
        #expect(body.descendants("tr").map { $0.children.map(\.name) } == [["td", "td"], ["td"]])
        #expect(DocumentText.extract(tree).text == "One twoThreeabxyz")
    }

    /// Blocks that meet with no white space get a line break between them in the page's copy; inline elements,
    /// blocks already apart and preformatted text are left alone, and the stored tree stays as the book had it.
    @Test func blocksThatMeetAreSeparatedInThePage() throws {
        let source = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><h1>Chapter One</h1><p>Alice <i>was</i></p>\n<p>tired<br/>of</p><div><p>it</p></div><div><p>all</p></div><P>x</P><P>y</P><pre><b>a</b><p>b</p></pre><p>end</p></body></html>"
        let directory = BookDirectory(url: URL.temporaryDirectory.appending(path: UUID().uuidString))
        try FileManager.default.createDirectory(at: directory.resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory.url) }
        try Data(source.utf8).write(to: directory.resource("0"))
        let files = PackageFiles(directory: directory, package: BookPackage(kind: .epub, entries: [.init(path: "c.xhtml", file: "0", isDocument: false)]))
        let page = try #require(try files.page("c.xhtml"))
        let text = DocumentText.extract(page.root).text
        #expect(text == "Chapter One\nAlice was\ntired\nof\nit\nall\nxy\nab\nend")
        // The page is served as this tree written out, which WebKit reads back as the same text.
        #expect(DocumentText.extract(try XMLTree.parse(XMLTree.serialize(page))).text == text)
        // The book's own file, which export writes back, is unchanged.
        #expect(try files.data("c.xhtml", 1_000_000) == Data(source.utf8))
        let chapter = ReaderChapter(id: "c.xhtml", title: "C", text: text)
        #expect(BookSearch.search("one alice", in: [chapter]).hits.count == 1)
        #expect(BookSearch.search("onealice", in: [chapter]).hits.isEmpty)
    }

    /// However deep tag soup nests, the tree stays one WebKit's XML parser accepts, with all of the text.
    @Test(arguments: [200, 5_000, 200_000])
    func deepTagSoupKeepsItsTextWithinTheDepthLimit(_ depth: Int) throws {
        let html = "<body>before" + String(repeating: "<div>", count: depth) + "deep" + String(repeating: "</div>", count: depth) + "<p>after</p>"
        let tree = try LenientHTML.tree(html)
        func height(_ node: XMLTree.Node) -> Int { 1 + (node.children.map(height).max() ?? 0) }
        #expect(height(tree) <= LenientHTML.maximumDepth + 1)
        let reparsed = try XMLTree.parse(XMLTree.serialize(XMLDocumentFile(doctype: nil, root: tree)))
        #expect(DocumentText.extract(reparsed).text == "beforedeepafter")
        // What follows the deep part is where it belongs, not inside it.
        #expect(DocumentText.root(of: tree).children.last?.name == "p")
    }

    /// Inline SVG in tag soup gets back the namespace and the mixed-case names XML needs to draw it.
    @Test func tagSoupKeepsInlineSVGDrawable() throws {
        let tree = try LenientHTML.tree("<body><svg viewbox='0 0 1 1' preserveAspectRatio=none><lineargradient id=g></lineargradient>"
                                        + "<foreignobject><p>t</p></foreignobject><image xlink:href='a.png'/></svg><p>x")
        let svg = try #require(tree.descendants("svg").first)
        #expect(svg.attributes["xmlns"] == "http://www.w3.org/2000/svg")
        #expect(svg.attributes["viewBox"] == "0 0 1 1")
        #expect(svg.attributes["preserveAspectRatio"] == "none")
        #expect(svg.children.map(\.name) == ["linearGradient", "foreignObject", "image"])
        #expect(svg.descendants("p").first?.attributes["xmlns"] == "http://www.w3.org/1999/xhtml")
        #expect(svg.descendants("image").first?.attributes["xlink:href"] == "a.png")
        _ = try XMLTree.parse(XMLTree.serialize(XMLDocumentFile(doctype: nil, root: tree)))
    }

    /// XML names are case-sensitive: `<Style>` is not a style sheet, and the page shows its text.
    @Test func onlyElementsNamedExactlyAreSkipped() throws {
        let page = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><Style>shown</Style><style>hidden</style><p>x</p></body></html>"
        #expect(DocumentText.extract(try XMLTree.parse(Data(page.utf8))).text == "shownx")
    }
}

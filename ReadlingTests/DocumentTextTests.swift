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
}

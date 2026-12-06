import Foundation
import Testing
import UIKit
@testable import Readling

/// What the reader's script makes of a page's text: where pages start, and where words are.
@MainActor
struct WebTextTests {
    /// A one-chapter book with this body, laid out in pages 300 points wide.
    private func open(body: String) async throws -> (chapter: WebChapter, text: String) {
        let directory = BookDirectory(url: URL.temporaryDirectory.appending(path: UUID().uuidString))
        try FileManager.default.createDirectory(at: directory.resources, withIntermediateDirectories: true)
        let page = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>T</title></head><body>\(body)</body></html>"
        try Data(page.utf8).write(to: directory.resource("0"))
        let files = PackageFiles(directory: directory, package: BookPackage(kind: .epub, entries: [.init(path: "chapter.xhtml", file: "0", isDocument: false)]))
        let text = DocumentText.extract(try #require(try files.page("chapter.xhtml")).root).text
        await WebViewPool.shared.ready()
        let book = WebBook(chapters: [ReaderChapter(id: "chapter.xhtml", title: "T", text: text, source: "chapter.xhtml", anchors: [:])],
                           files: files, encrypted: [])
        let chapter = WebChapter(number: 0, book: book, frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        chapter.apply(WebChapterStyle(layout: ReaderLayout(), ink: "rgba(0, 0, 0, 1.0)", accent: "rgba(0, 0, 255, 1.0)", isDark: false,
                                      paged: true, pageWidth: 300))
        for _ in 0..<200 where chapter.pageCount == nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(chapter.pageCount != nil)
        return (chapter, text)
    }

    /// Text that isn't shown has no place on any page; however much of it there is, the pages after it still start
    /// where they start. (A long hidden block used to end the search for a page's start before it.)
    @Test func pagesStartWhereTheyDoAfterHiddenText() async throws {
        let paragraph = "<p>" + String(repeating: "Alice was beginning to get very tired of sitting by her sister on the bank. ", count: 6) + "</p>"
        let hidden = "<div style=\"display: none\">" + String(repeating: "<p>" + String(repeating: "hidden words ", count: 60) + "</p>", count: 8) + "</div>"
        let (chapter, text) = try await open(body: String(repeating: paragraph, count: 12) + hidden + String(repeating: paragraph, count: 12))
        defer { chapter.close() }
        #expect(await chapter.documentText() == text)
        let count = try #require(chapter.pageCount)
        #expect(count > 6)
        var last = -1
        for page in 0..<count {
            let start = await chapter.start(ofPage: page)
            #expect(start > last, "page \(page) starts at \(start), after \(last)")
            #expect(await chapter.page(of: start) == page, "page \(page) starts at \(start)")
            last = start
        }
        // An offset in the hidden text is at the next text shown.
        let inside = (text as NSString).range(of: "hidden words").location + 700
        let after = (text as NSString).range(of: "Alice", options: [], range: NSRange(location: inside, length: (text as NSString).length - inside)).location
        #expect(await chapter.page(of: inside) == chapter.page(of: after))
    }

    /// Words are found as the page lays them out: across inline elements, never from one block or cell into the
    /// next. Blocks that meet with nothing between them get a line break in the page, so the text has one there
    /// too. Accented letters are letters.
    @Test func wordsEndWhereBlocksDo() async throws {
        let (chapter, text) = try await open(body: "<h1>Chapter One</h1><p>Alice was a <b>W</b>ord in a café.<br/>Next</p>"
                                                + "<table><tr><td>One</td><td>two</td></tr></table><Style>Shown</Style><p>end</p>")
        defer { chapter.close() }
        #expect(text == "Chapter One\nAlice was a Word in a café.\nNext\nOne\ntwo\nShown\nend")
        #expect(await chapter.documentText() == text)
        let words = try #require(await chapter.pageWords())
        #expect(words.map { (text as NSString).substring(with: $0) }
                == ["Chapter", "One", "Alice", "was", "a", "Word", "in", "a", "café", "Next", "One", "two", "Shown", "end"])
    }

    /// Whoever waits for a chapter's layout is let go when the chapter is closed first.
    @Test func closingLetsGoOfThoseWaitingForTheLayout() async throws {
        await WebViewPool.shared.ready()
        let directory = BookDirectory(url: URL.temporaryDirectory.appending(path: UUID().uuidString))
        let book = WebBook(chapters: [ReaderChapter(id: "missing.xhtml", title: "T", text: "", source: "missing.xhtml", anchors: [:])],
                           files: PackageFiles(directory: directory, package: BookPackage(kind: .epub, entries: [])), encrypted: [])
        let chapter = WebChapter(number: 0, book: book, frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        let waiting = Task { @MainActor in await chapter.laidOut() }
        await Task.yield()
        chapter.close()
        #expect(await waiting.value == false)
        #expect(await chapter.laidOut() == false)
    }
}

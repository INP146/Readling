import Foundation
import Testing
import UIKit
@testable import Readling

/// Pages are the columns a chapter overflows its page by. A book's own styling of `html` and `body` must not stop
/// that: one whose stylesheet said `body { overflow-x: hidden }` had every chapter come out as a single page.
@MainActor
struct WebPagingTests {
    private func pageCount(bodyStyle: String, htmlStyle: String = "") async throws -> Int {
        let directory = BookDirectory(url: URL.temporaryDirectory.appending(path: UUID().uuidString))
        try FileManager.default.createDirectory(at: directory.resources, withIntermediateDirectories: true)
        let paragraph = "<p>" + String(repeating: "Alice was beginning to get very tired of sitting by her sister on the bank. ", count: 12) + "</p>"
        let page = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>T</title><link rel="stylesheet" type="text/css" href="book.css"/></head>
        <body>\(String(repeating: paragraph, count: 30))</body></html>
        """
        try Data(page.utf8).write(to: directory.resource("0"))
        try Data("html { \(htmlStyle) } body { \(bodyStyle) }".utf8).write(to: directory.resource("1"))
        let package = BookPackage(kind: .epub, entries: [.init(path: "chapter.xhtml", file: "0", isDocument: false),
                                                         .init(path: "book.css", file: "1", isDocument: false)])
        await WebViewPool.shared.ready()
        let book = WebBook(chapters: [ReaderChapter(id: "chapter.xhtml", title: "T", text: "", source: "chapter.xhtml", anchors: [:])],
                           files: PackageFiles(directory: directory, package: package), encrypted: [])
        let chapter = WebChapter(number: 0, book: book, frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        defer { chapter.close() }
        chapter.apply(WebChapterStyle(layout: ReaderLayout(), ink: "rgba(0, 0, 0, 1.0)", accent: "rgba(0, 0, 255, 1.0)", isDark: false,
                                      paged: true, pageWidth: 300))
        for _ in 0..<200 where chapter.pageCount == nil { try await Task.sleep(for: .milliseconds(50)) }
        return try #require(chapter.pageCount)
    }

    @Test(arguments: [
        "overflow-x: hidden;", "overflow: hidden; height: 100%;", "overflow: auto;", "display: flex;", "display: grid;",
        "position: fixed; top: 0; left: 0;", "position: absolute;", "float: left;", "width: 50%;", "max-width: 20em; margin: 0 auto;",
        "column-count: 1;", "max-height: 100vh;", "transform: translateZ(0);",
    ])
    func bookStylesOnBodyKeepThePages(_ style: String) async throws {
        let plain = try await pageCount(bodyStyle: "")
        #expect(plain > 5)
        #expect(try await pageCount(bodyStyle: style) == plain, "body { \(style) }")
    }

    @Test(arguments: ["overflow: hidden; height: 100%;", "position: fixed;", "columns: 2;", "display: flex;", "width: 20em;"])
    func bookStylesOnTheRootKeepThePages(_ style: String) async throws {
        let plain = try await pageCount(bodyStyle: "")
        #expect(try await pageCount(bodyStyle: "", htmlStyle: style) == plain, "html { \(style) }")
    }
}

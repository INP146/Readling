import Foundation

extension LibraryStore {
    /// Starts the first web view ahead of time when the shelf has a book read in one (an EPUB); starting one takes
    /// most of a second, and whoever only reads text is spared the web content process. A book imported later
    /// starts it then.
    func prewarmWebViews() async {
        let directories = books.filter { !$0.isSample && $0.hasPackage == true }.map { directory(for: $0.id) }
        let found = await Task.detached(priority: .utility) {
            struct Stored: Decodable { var kind: BookPackage.Kind }
            return directories.contains { directory in
                (try? JSONDecoder().decode(Stored.self, from: Data(contentsOf: directory.package)))?.kind == .epub
            }
        }.value
        if found { WebViewPool.shared.prewarm() }
    }

    /// What the reader's web views need to show a book built for them (`BookContent.Format.web`): its stored files,
    /// and which of them are encrypted and must not be served.
    func webBook(for book: ReaderBook, content: BookContent) async throws -> WebBook {
        let directory = directory(for: book.id)
        let files = try await Task.detached(priority: .userInitiated) {
            let package = try JSONDecoder().decode(BookPackage.self, from: Data(contentsOf: directory.package))
            let files = PackageFiles(directory: directory, package: package)
            let opf = try? EPUBPackageDocument(files.data, encryptionPath: files.path(matching: "meta-inf/encryption.xml"))
            return (files, opf?.encrypted ?? [])
        }.value
        await WebViewPool.shared.ready()
        return WebBook(chapters: content.chapters, files: files.0, encrypted: files.1)
    }
}

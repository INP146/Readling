import SwiftUI

@main
struct ReadlingApp: App {
    /// The one library store. It is made here, where it is made once, and not as a view's `@State` default: that
    /// expression runs every time the view is created, and a store starts migrating and rebuilding books as it is
    /// made, so each extra one rebuilt the same books and wrote the library again (and, by changing observed state
    /// while the app's body was being evaluated, caused yet another).
    @State private var store: LibraryStore

    init() {
        // UI tests launch with `-freshLibrary` to start from an empty library of their own, leaving the reader's
        // books and places alone.
        let fresh = ProcessInfo.processInfo.arguments.contains("-freshLibrary")
        let store = LibraryStore(fileURL: fresh
            ? URL.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "library.json") : nil)
        _store = State(initialValue: store)
        // UI tests launch with `-importBook <path>` to have a book of their own on the shelf, e.g. an EPUB fixture.
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-importBook"), index + 1 < arguments.count {
            let url = URL(fileURLWithPath: arguments[index + 1])
            Task { @MainActor in _ = try? await store.importBook(url: url) }
        }
        // EPUBs are read in web views; the first one takes a while to start, so it starts now if there is an EPUB.
        Task { @MainActor in await store.prewarmWebViews() }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(store: store)
                .tint(.accent)
        }
    }
}

extension URL {
    /// Everything the app keeps: the library, books, downloaded dictionaries and the reader's background.
    static let appData = URL.applicationSupportDirectory.appendingPathComponent("Readling", isDirectory: true)
}

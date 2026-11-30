import SwiftUI

struct ReaderRoute: Identifiable {
    let id = UUID()
    var bookID: UUID
    var chapter: Int?
    var offset: Int?
}

struct ContentView: View {
    /// Made once by `ReadlingApp`: a store here would be made again each time the view is.
    let store: LibraryStore
    @State private var tab = 0
    @State private var route: ReaderRoute?
    @Environment(\.scenePhase) private var scenePhase
    private let downloads = DictionaryDownloads.shared

    var body: some View {
        if let version = store.newerDataVersion {
            NewerDataView(store: store, version: version)
        } else {
            tabs
        }
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            Tab("书架", systemImage: "books.vertical", value: 0) {
                LibraryView(store: store) { route = $0 }
            }
            Tab("生词本", systemImage: "bookmark", value: 1) {
                WordsView(store: store) { route = $0 }
            }
            .badge(store.favorites.filter { $0.isDue(at: .now) }.count)
            Tab("设置", systemImage: "gearshape", value: 2) {
                SettingsView(store: store)
            }
            .badge(downloads.updates.isEmpty ? 0 : 1)
        }
        .tint(.accent)
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { Task { await downloads.refreshIfStale() } }
        }
        .fullScreenCover(item: $route) { value in
            ReaderView(store: store, bookID: value.bookID, requestedChapter: value.chapter, requestedOffset: value.offset)
        }
        .alert("没有保存成功", isPresented: Binding(get: { store.errorMessage != nil && route == nil },
                                              set: { if !$0 { store.errorMessage = nil } })) {
            Button("好", role: .cancel) { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
    }
}

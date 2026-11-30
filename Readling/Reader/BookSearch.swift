import SwiftUI
import UIKit

struct BookSearchHit: Identifiable, Sendable {
    var id: Int
    var chapter: Int
    var offset: Int
    var snippet: AttributedString
}

enum BookSearch {
    /// Case- and diacritic-insensitive matches across chapters, in reading order.
    nonisolated static func search(_ query: String, in chapters: [ReaderChapter], limit: Int = 300) -> (hits: [BookSearchHit], truncated: Bool) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return ([], false) }
        var hits: [BookSearchHit] = []
        for (index, chapter) in chapters.enumerated() {
            let text = chapter.text as NSString
            var start = 0
            while start < text.length {
                let found = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive],
                                       range: NSRange(location: start, length: text.length - start))
                guard found.location != NSNotFound else { break }
                guard hits.count < limit else { return (hits, true) }
                hits.append(BookSearchHit(id: hits.count, chapter: index, offset: found.location, snippet: snippet(text, around: found)))
                start = NSMaxRange(found)
            }
        }
        return (hits, false)
    }

    nonisolated private static func snippet(_ text: NSString, around match: NSRange) -> AttributedString {
        // Start and end on composed-character boundaries so emoji never split.
        let lower = text.rangeOfComposedCharacterSequence(at: max(0, match.location - 30)).location
        let upperIndex = min(text.length - 1, NSMaxRange(match) + 60)
        let upper = upperIndex < NSMaxRange(match) ? NSMaxRange(match) : NSMaxRange(text.rangeOfComposedCharacterSequence(at: upperIndex))
        func clean(_ string: String) -> String {
            string.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: ChapterTextBuilder.lineSeparator, with: " ")
                .replacingOccurrences(of: ChapterTextBuilder.attachment, with: " ")
        }
        var result = AttributedString(lower > 0 ? "…" : "")
        result += AttributedString(clean(text.substring(with: NSRange(location: lower, length: match.location - lower))))
        var found = AttributedString(clean(text.substring(with: match)))
        found.inlinePresentationIntent = .stronglyEmphasized
        found.foregroundColor = Color.accent
        result += found
        result += AttributedString(clean(text.substring(with: NSRange(location: NSMaxRange(match), length: upper - NSMaxRange(match)))))
        if upper < text.length { result += AttributedString("…") }
        return result
    }
}

struct BookSearchView: View {
    let chapters: [ReaderChapter]
    var onSelect: (_ chapter: Int, _ offset: Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var hits: [BookSearchHit] = []
    @State private var truncated = false
    @State private var searchedQuery = ""

    var body: some View {
        NavigationStack {
            List {
                if !hits.isEmpty {
                    Section {
                        ForEach(hits) { hit in
                            Button { onSelect(hit.chapter, hit.offset); dismiss() } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(chapters.indices.contains(hit.chapter) ? chapters[hit.chapter].title : "")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    Text(hit.snippet).font(.subheadline).foregroundStyle(.primary).lineLimit(3)
                                }
                            }
                        }
                    } header: {
                        Text(truncated ? "显示前 \(hits.count) 条结果" : "共 \(hits.count) 条结果")
                    }
                }
            }
            .overlay {
                if !searchedQuery.isEmpty && hits.isEmpty { ContentUnavailableView.search(text: searchedQuery) }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索本书")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .task(id: query) {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                let needle = query
                let chapters = chapters
                let result = await Task.detached(priority: .userInitiated) { BookSearch.search(needle, in: chapters) }.value
                guard !Task.isCancelled else { return }
                hits = result.hits
                truncated = result.truncated
                searchedQuery = needle.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .navigationTitle("搜索").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } } }
        }
        .presentationDetents([.large])
    }
}

import PhotosUI
import SwiftUI

/// The app's own Settings tab, laid out like the system Settings app but in
/// the app's paper and card colors.
struct SettingsView: View {
    let store: LibraryStore

    var body: some View {
        NavigationStack {
            SettingsList {
                Section {
                    NavigationLink { ReaderPreferencesView() } label: {
                        SettingsIconLabel("阅读器设置", systemImage: "book.pages.fill", color: .accent)
                    }
                    NavigationLink { DictionarySettingsView() } label: {
                        HStack {
                            SettingsIconLabel("词典", systemImage: "character.book.closed.fill", color: .accent)
                            Spacer()
                            if !DictionaryDownloads.shared.updates.isEmpty { UpdateBadge() }
                        }
                    }
                    NavigationLink { TranslationSettingsView() } label: {
                        SettingsIconLabel("翻译", systemImage: "translate", color: .accent)
                    }
                    NavigationLink { AISettingsView() } label: {
                        SettingsIconLabel("AI 服务", systemImage: "sparkles", color: .accent)
                    }
                }
                Section {
                    NavigationLink { AboutView(store: store) } label: {
                        SettingsIconLabel("关于", systemImage: "info", color: .gray)
                    }
                }
            }
            .navigationTitle("设置")
        }
    }
}

/// A row title with a white glyph on a colored rounded square, as in the system Settings app.
private struct SettingsIconLabel: View {
    var title: LocalizedStringKey
    var systemImage: String
    var color: Color
    @ScaledMetric(relativeTo: .body) private var size = 29.0

    init(_ title: LocalizedStringKey, systemImage: String, color: Color) {
        self.title = title
        self.systemImage = systemImage
        self.color = color
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            // Fit every glyph in the same box so wide ones like "translate" stay inside the square.
            Image(systemName: systemImage)
                .resizable()
                .scaledToFit()
                .fontWeight(.semibold)
                .foregroundStyle(.white)
                .frame(width: size * 0.7, height: size * 0.6)
                .frame(width: size, height: size)
                .background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.23))
        }
    }
}

/// The red "1" the system Settings app puts on a row with a pending update.
private struct UpdateBadge: View {
    @ScaledMetric(relativeTo: .body) private var size = 22.0

    var body: some View {
        Text(verbatim: "1")
            .font(.system(size: size * 0.68, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(.red, in: Circle())
            .accessibilityLabel("有更新")
    }
}

// MARK: Shared pieces

/// A grouped settings list on the app's paper background with card rows, as in
/// the library and word list, instead of the system grays.
struct SettingsList<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        List { content.listRowBackground(Color.card) }
            .scrollContentBackground(.hidden)
            .background(Color.paper)
    }
}

/// A titled slider with its value on the trailing side, for settings forms.
struct ReaderSettingSlider: View {
    var title: LocalizedStringKey
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double
    var format: (Double) -> String

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text(verbatim: format(value)).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range, step: step).accessibilityLabel(title)
        }
    }
}

extension ReaderTheme {
    var title: LocalizedStringKey {
        switch id {
        case "paper": "米白"
        case "white": "纯白"
        case "parchment": "羊皮纸"
        case "green": "豆沙绿"
        case "blue": "雾蓝"
        case "night": "墨绿夜"
        case "black": "纯黑"
        case "slate": "石板灰"
        default: LocalizedStringKey(id)
        }
    }
}

extension ReaderBackdrop {
    /// Loads a picture chosen in the photo picker and saves it as the custom background.
    @MainActor static func saveCustomImage(from item: PhotosPickerItem) async throws {
        guard let data = try await item.loadTransferable(type: Data.self) else { throw CocoaError(.fileReadUnknown) }
        try saveCustomImage(data)
    }
}

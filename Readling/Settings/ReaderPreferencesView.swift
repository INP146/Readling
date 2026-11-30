import PhotosUI
import SwiftUI

/// The same settings as the reader's own panel, sharing its stored values.
/// Screen brightness stays in the reader: it only lasts while a book is open.
struct ReaderPreferencesView: View {
    @AppStorage(SettingsKeys.readerFont) private var fontSize = ReaderTypography.defaultSize
    @AppStorage(SettingsKeys.readerTypeface) private var typeface = ReaderTypeface.newYork
    @AppStorage(SettingsKeys.readerLineSpacing) private var lineSpacing = ReaderLayout.defaultLineSpacing
    @AppStorage(SettingsKeys.readerParagraphSpacing) private var paragraphSpacing = ReaderLayout.defaultParagraphSpacing
    @AppStorage(SettingsKeys.readerMargin) private var margin = ReaderLayout.defaultMargin
    @AppStorage(SettingsKeys.readerAppearance) private var appearance = "system"
    @AppStorage(SettingsKeys.readerDayTheme) private var dayTheme = ReaderTheme.defaultDay
    @AppStorage(SettingsKeys.readerNightTheme) private var nightTheme = ReaderTheme.defaultNight
    @AppStorage(SettingsKeys.readerBackdrop) private var backdrop = ReaderBackdrop.plain
    @AppStorage(SettingsKeys.readerBackdropVersion) private var backdropVersion = 0
    @AppStorage(SettingsKeys.readerPageTurn) private var pageTurn = PageTurn.scroll
    @AppStorage(SettingsKeys.readerEyeCare) private var eyeCare = false
    @AppStorage(SettingsKeys.readerAutoSpeed) private var autoSpeed = 3
    @AppStorage(SettingsKeys.readerKeepAwake) private var keepAwake = false
    @State private var photo: PhotosPickerItem?
    @State private var photoError = false

    private var palette: ReaderPalette { ReaderPalette(day: dayTheme, night: nightTheme) }
    private var hasCustomImage: Bool { _ = backdropVersion; return ReaderBackdrop.customImage != nil }

    var body: some View {
        SettingsList {
            Section {
                preview
            }
            Section("文字") {
                Picker("字体", selection: $typeface) {
                    ForEach(ReaderTypeface.allCases) { item in
                        Text(item.title).font(Font(ReaderTypography.font(item, size: 17) as CTFont)).tag(item)
                    }
                }
                .pickerStyle(.navigationLink)
                Stepper(value: $fontSize, in: ReaderTypography.sizeRange, step: 1) {
                    LabeledContent("字号") { Text("\(Int(fontSize))").monospacedDigit() }
                }
            }
            Section {
                ReaderSettingSlider(title: "行距", value: $lineSpacing, range: 1.0...2.2, step: 0.05) { String(format: "%.2f", $0) }
                ReaderSettingSlider(title: "段距", value: $paragraphSpacing, range: 0...1.5, step: 0.05) { String(format: "%.2f", $0) }
                ReaderSettingSlider(title: "页边距", value: $margin, range: 12...48, step: 2) { "\(Int($0))" }
                Button("恢复默认间距") {
                    lineSpacing = ReaderLayout.defaultLineSpacing
                    paragraphSpacing = ReaderLayout.defaultParagraphSpacing
                    margin = ReaderLayout.defaultMargin
                }
                .disabled(lineSpacing == ReaderLayout.defaultLineSpacing && paragraphSpacing == ReaderLayout.defaultParagraphSpacing
                    && margin == ReaderLayout.defaultMargin)
            } header: { Text("间距") }
            Section("外观") {
                Picker("外观", selection: $appearance) {
                    Text("跟随系统").tag("system")
                    Text("日间").tag("light")
                    Text("夜间").tag("dark")
                }
                themePicker("日间配色", selection: $dayTheme, dark: false)
                themePicker("夜间配色", selection: $nightTheme, dark: true)
                Picker("背景", selection: $backdrop) {
                    ForEach(ReaderBackdrop.allCases.filter { $0 != .custom || hasCustomImage }) { item in
                        Text(item.title).tag(item)
                    }
                }
                PhotosPicker(selection: $photo, matching: .images) {
                    Text(hasCustomImage ? "更换背景图片" : "从相册选择背景图片")
                }
                Toggle("护眼模式", isOn: $eyeCare)
            }
            Section("翻页") {
                Picker("翻页方式", selection: $pageTurn) {
                    ForEach(PageTurn.allCases) { item in Text(item.title).tag(item) }
                }
                Stepper(value: $autoSpeed, in: 1...10) {
                    LabeledContent("自动阅读速度") { Text("\(autoSpeed)").monospacedDigit() }
                }
            }
            Section {
                Toggle("阅读时屏幕常亮", isOn: $keepAwake)
            } footer: {
                Text("自动阅读时屏幕总是保持常亮。")
            }
        }
        .navigationTitle("阅读器设置")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task {
                do {
                    try await ReaderBackdrop.saveCustomImage(from: item)
                    backdropVersion += 1
                    backdrop = .custom
                } catch {
                    photoError = true
                }
                photo = nil
            }
        }
        .alert("无法使用这张图片", isPresented: $photoError) { Button("好", role: .cancel) {} }
    }

    /// A few lines set as the reader would set them, on the current day or night page.
    private var preview: some View {
        let font = ReaderTypography.font(typeface, size: fontSize)
        let theme = appearance == "dark" ? palette.night : appearance == "light" ? palette.day : nil
        return Text(verbatim: "Alice was beginning to get very tired of sitting by her sister on the bank, and of having nothing to do.")
            .font(Font(font as CTFont))
            .lineSpacing(max(0, font.lineHeight * (lineSpacing - 1)))
            .foregroundStyle(Color(uiColor: palette.ink))
            .padding(.horizontal, margin)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { BackdropRepresentable(backdrop: backdrop, palette: palette, version: backdropVersion) }
            .environment(\.colorScheme, theme.map { $0.isDark ? .dark : .light } ?? colorScheme)
            .listRowInsets(EdgeInsets())
            .accessibilityHidden(true)
    }

    @Environment(\.colorScheme) private var colorScheme

    private func themePicker(_ title: LocalizedStringKey, selection: Binding<String>, dark: Bool) -> some View {
        NavigationLink {
            SettingsList {
                ForEach(ReaderTheme.all.filter { $0.isDark == dark }) { theme in
                    Button { selection.wrappedValue = theme.id } label: {
                        HStack(spacing: 12) {
                            ReaderThemeSwatch(theme: theme)
                            Text(theme.title).foregroundStyle(.primary)
                            Spacer()
                            if theme.id == ReaderTheme.named(selection.wrappedValue, dark: dark).id {
                                Image(systemName: "checkmark").foregroundStyle(Color.accent)
                            }
                        }
                    }
                    .accessibilityAddTraits(theme.id == selection.wrappedValue ? .isSelected : [])
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
        } label: {
            LabeledContent(title) {
                HStack(spacing: 8) {
                    ReaderThemeSwatch(theme: ReaderTheme.named(selection.wrappedValue, dark: dark), size: 24)
                    Text(ReaderTheme.named(selection.wrappedValue, dark: dark).title)
                }
            }
        }
    }
}

private struct ReaderThemeSwatch: View {
    var theme: ReaderTheme
    var size: CGFloat = 32

    var body: some View {
        Text(verbatim: "Aa")
            .font(.system(size: size * 0.38, weight: .medium))
            .foregroundStyle(Color(hex: theme.ink))
            .frame(width: size, height: size)
            .background(Color(hex: theme.paper), in: Circle())
            .overlay { Circle().strokeBorder(Color.primary.opacity(0.15)) }
            .accessibilityHidden(true)
    }
}

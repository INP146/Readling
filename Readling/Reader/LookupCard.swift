import AVFoundation
import SwiftUI
@preconcurrency import Translation
import UIKit

/// The definition appears next to the text instead of in a modal sheet, so the
/// sentence stays visible while reading the meaning.
struct LookupCard: View {
    let selection: ReadingSelection
    let entry: DictionaryEntry?
    let isSaved: Bool
    /// The card takes the reading theme's toolbar shade and ink, like the bars around the page.
    var palette = ReaderPalette(day: ReaderTheme.defaultDay, night: ReaderTheme.defaultNight)
    /// Passes the machine translation shown in place of a dictionary entry, to keep with the saved word.
    var onToggleSaved: ((text: String, source: String)?) -> Void
    @AppStorage(SettingsKeys.dictionaryExpandByDefault) private var expandByDefault = false
    @AppStorage(TranslationService.automaticKey) private var automaticTranslation = true
    @State private var expanded: Bool?
    @State private var openPhrases: Set<String> = []
    @State private var copied = false
    @State private var translation: TranslationService.Result?
    @State private var translationError: TranslationFailure?
    @State private var translationAttempt = 0
    @State private var languagePack: TranslationSession.Configuration?

    private var isExpanded: Bool { expanded ?? expandByDefault }

    private var wordCount: Int { selection.text.split(whereSeparator: \.isWhitespace).count }
    /// A sentence or a longer run of words.
    private var isExpression: Bool { wordCount > 3 }
    /// Nothing in the dictionary for a sentence: the card is just its translation, without repeating the text.
    private var isTranslationOnly: Bool { entry == nil && isExpression }

    private var translationRequest: TranslationRequest {
        if wordCount == 1 { return .explain(word: selection.text, sentence: selection.sentence) }
        let context = selection.sentence.isEmpty || selection.sentence == selection.text ? nil : selection.sentence
        return .translate(selection.text, context: context)
    }

    private var savedTranslation: (text: String, source: String)? {
        guard let translation, translation.isFinal else { return nil }
        return (translation.text, "机器翻译 · \(translation.providerTitle)")
    }

    private var isLikelyName: Bool {
        guard let first = selection.text.first, first.isUppercase else { return false }
        return !selection.sentence.hasPrefix(selection.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: isTranslationOnly ? .top : .firstTextBaseline, spacing: 8) {
                    if isTranslationOnly {
                        // The sentence stays in view on the page above, so the translation takes its place.
                        translationView.frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(entry?.headword ?? selection.text)
                            .font(.system(.title2, design: .serif).weight(.semibold))
                            .lineLimit(2).minimumScaleFactor(0.7)
                        if let phonetic = entry?.phonetic, !phonetic.isEmpty {
                            Text("/\(phonetic)/").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Button { Pronunciation.speak(entry?.headword ?? selection.text) } label: {
                        Image(systemName: "speaker.wave.2").font(.subheadline)
                    }
                    .accessibilityLabel("朗读")
                    .accessibilityIdentifier("speak-selection")
                    Spacer(minLength: 0)
                    Button { onToggleSaved(savedTranslation) } label: {
                        Image(systemName: isSaved ? "star.fill" : "star").font(.body).foregroundStyle(Color.accent)
                    }
                    .accessibilityLabel(isSaved ? "已在生词本" : "加入生词本")
                    .accessibilityIdentifier("save-selection")
                }
                if let entry {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            summary(entry)
                            if isExpanded { details(entry) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    }
                    .frame(maxHeight: isExpanded ? 340 : 160)
                    .fixedSize(horizontal: false, vertical: true)
                } else if !isTranslationOnly {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(selection.text.contains(" ") ? "离线词典里没有这个词组。"
                                 : isLikelyName ? "离线词典里没有这个词，它可能是人名或地名。" : "离线词典里没有这个词。")
                                .font(.callout)
                            if DictionaryDownloads.shared.hasMoreToDownload {
                                Text("可在“设置 › 词典”下载更多词库。").font(.caption)
                            }
                        }
                        .foregroundStyle(.secondary)
                        translationView
                    }
                }
            }
            .foregroundStyle(Color(uiColor: palette.ink))
            // What the edit menu offered, which the card replaces.
            HStack(spacing: 0) {
                Button {
                    UIPasteboard.general.string = selection.text
                    copied = true
                } label: {
                    Label(copied ? "已拷贝" : "拷贝", systemImage: copied ? "checkmark" : "doc.on.doc").frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("copy-selection")
                ShareLink(item: selection.text) {
                    Label("分享", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("share-selection")
                if entry != nil {
                    Button { withAnimation(.snappy(duration: 0.25)) { expanded = !isExpanded } } label: {
                        Label(isExpanded ? "收起" : "展开", systemImage: isExpanded ? "chevron.up" : "chevron.down")
                            .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("expand-lookup")
                }
            }
            .font(.subheadline)
            .buttonStyle(.borderless)
        }
        .task(id: translationAttempt) { await translate() }
        .translationTask(languagePack) { session in
            // The system asks before downloading; once it's in, try again.
            if (try? await session.prepareTranslation()) != nil { translationAttempt += 1 }
        }
        .padding(16)
        .background(Color(uiColor: palette.chrome), in: RoundedRectangle(cornerRadius: 20))
        .tint(.accent)
        .accessibilityIdentifier("lookup-card")
    }

    /// Fills in for a missing dictionary entry: the engine's answer, or why there is none.
    @ViewBuilder private var translationView: some View {
        if let translation {
            // A word translated on its own, out of context, is a guess; keep it quieter than a definition.
            let isGuess = !isExpression && !translation.canExplain
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text(translation.text).font(.callout)
                        .foregroundStyle(isGuess ? .secondary : .primary)
                        .accessibilityIdentifier("translation")
                    Text("机器翻译 · \(translation.providerTitle)").font(.caption2).foregroundStyle(.secondary)
                    if let notice = translation.notice {
                        Text(notice).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .frame(maxHeight: 160)
            .fixedSize(horizontal: false, vertical: true)
        } else if let translationError {
            HStack(alignment: .firstTextBaseline) {
                Text(translationError.localizedDescription).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                switch translationError {
                case .needsLanguagePack:
                    Button("下载") { languagePack = .init(source: TranslationService.source, target: TranslationService.target) }
                        .font(.subheadline)
                case .unsupported, .notConfigured: EmptyView()
                case .offline, .failed: Button("重试") { translationAttempt += 1 }.font(.subheadline)
                }
            }
        } else if automaticTranslation || translationAttempt > 0 {
            ProgressView().controlSize(.small)
        } else {
            Button("显示译文") { translationAttempt += 1 }
                .font(.subheadline)
                .accessibilityIdentifier("show-translation")
        }
    }

    private func translate() async {
        guard entry == nil, automaticTranslation || translationAttempt > 0 else { return }
        translation = nil
        translationError = nil
        do {
            for try await result in TranslationService.shared.run(translationRequest) { translation = result }
        } catch is CancellationError {
        } catch {
            translation = nil
            translationError = error as? TranslationFailure ?? .failed(error.localizedDescription)
        }
    }

    /// What the card always shows: the short definition and how the tapped form relates to it.
    @ViewBuilder private func summary(_ entry: DictionaryEntry) -> some View {
        if let inflected = entry.inflectedFrom, inflected.lowercased() != entry.headword.lowercased() {
            let kinds = entry.forms.filter { $0.word.lowercased() == inflected.lowercased() }.map { DictionaryEntry.Form.title($0.kind) }
            Text(kinds.isEmpty ? "\(inflected) 是 \(entry.headword) 的变形" : "\(inflected) 是 \(entry.headword) 的\(kinds.joined(separator: "、"))")
                .font(.caption).foregroundStyle(.secondary)
        }
        Text(entry.definition).font(.callout)
        if let own = entry.ownSense, let inflected = entry.inflectedFrom {
            (Text("\(inflected) 本身：").foregroundStyle(.secondary) + Text(own.replacingOccurrences(of: "\n", with: "  ")))
                .font(.footnote)
        }
    }

    @ViewBuilder private func details(_ entry: DictionaryEntry) -> some View {
        let more = entry.moreTranslation
        if !more.isEmpty { Text(more).font(.callout) }
        if !entry.englishDefinition.isEmpty {
            section("英文释义") { Text(entry.englishDefinition).font(.callout) }
        }
        let forms = entry.formLabels
        if !forms.isEmpty {
            section("词形") { Text(forms.joined(separator: " · ")).font(.callout) }
        }
        let labels = entry.levelLabels
        if !labels.isEmpty {
            section("等级") { Text(labels.joined(separator: " · ")).font(.callout) }
        }
        let phrases = WordDictionary.shared.phrases(startingWith: entry.headword)
        if !phrases.isEmpty {
            section("短语") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(phrases, id: \.headword) { phrase in phraseRow(phrase) }
                }
            }
        }
        Text("来源：ECDICT · \(entry.source)").font(.caption2).foregroundStyle(.secondary)
    }

    private func phraseRow(_ phrase: DictionaryEntry) -> some View {
        let open = openPhrases.contains(phrase.headword)
        return Button {
            if open { openPhrases.remove(phrase.headword) } else { openPhrases.insert(phrase.headword) }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(phrase.headword).font(.callout.weight(.medium))
                Text(open ? phrase.definition : phrase.definition.replacingOccurrences(of: "\n", with: "  "))
                    .font(.footnote).foregroundStyle(.secondary)
                    .lineLimit(open ? nil : 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func section(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }
}

extension DictionaryEntry.Form {
    static func title(_ kind: String) -> String {
        switch kind {
        case "p": String(localized: "过去式")
        case "d": String(localized: "过去分词")
        case "i": String(localized: "现在分词")
        case "3": String(localized: "第三人称单数")
        case "r": String(localized: "比较级")
        case "t": String(localized: "最高级")
        case "s": String(localized: "复数")
        default: kind
        }
    }
}

extension DictionaryEntry {
    /// "过去式/过去分词 peeped", one item per distinct form.
    var formLabels: [String] {
        var order: [String] = []
        var kinds: [String: [String]] = [:]
        for form in forms {
            if kinds[form.word] == nil { order.append(form.word) }
            kinds[form.word, default: []].append(Form.title(form.kind))
        }
        return order.map { "\(kinds[$0]!.joined(separator: "/")) \($0)" }
    }

    /// Exam lists the word is on, Collins stars and the Oxford 3000 mark.
    var levelLabels: [String] {
        let exams: [(String, String)] = [("zk", "中考"), ("gk", "高考"), ("cet4", "四级"), ("cet6", "六级"), ("ky", "考研"),
                                         ("ielts", "雅思"), ("toefl", "托福"), ("gre", "GRE")]
        var labels = exams.filter { tags.contains($0.0) }.map { String(localized: String.LocalizationValue($0.1)) }
        if collins > 0 { labels.append(String(localized: "柯林斯") + " " + String(repeating: "★", count: collins)) }
        if isOxford3000 { labels.append(String(localized: "牛津 3000")) }
        return labels
    }
}

/// Reads a word aloud with the system's offline voices.
@MainActor
enum Pronunciation {
    private static let synthesizer = AVSpeechSynthesizer()
    private static let session = SessionRelease()

    static func speak(_ text: String) {
        // The default session category is silenced by the ring/silent switch, so a tap on the
        // speaker button would do nothing on a muted phone. Play as spoken audio instead, ducking
        // whatever else is playing and handing it back when done.
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? audio.setActive(true)
        let accent = UserDefaults.standard.string(forKey: SettingsKeys.dictionaryAccent) ?? "en-US"
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: accent)
        synthesizer.delegate = session
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
    }

    /// Deactivates the audio session once nothing is left to say, so ducked audio comes back.
    private final class SessionRelease: NSObject, AVSpeechSynthesizerDelegate {
        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            release()
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
            release()
        }

        private func release() {
            // A cancel from stopSpeaking arrives while the next word is already queued.
            Task { @MainActor in
                guard !Pronunciation.synthesizer.isSpeaking else { return }
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }
}

/// Places the lookup card just below the word, or above it when there's no room below,
/// with the pointer (the first subview, drawn behind the card) poking out at the word.
struct LookupBubbleLayout: Layout {
    /// The word's frame in the layout's coordinates; nil puts the card at the top.
    var anchor: CGRect?
    var margin: CGFloat = 12
    var gap: CGFloat = 10
    var maxWidth: CGFloat = 440

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let pointer = subviews[0], card = subviews[1]
        let width = max(0, min(bounds.width - 2 * margin, maxWidth))
        let height = card.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        let top = bounds.minY + margin, bottom = bounds.maxY - margin

        guard let anchor = anchor?.offsetBy(dx: bounds.minX, dy: bounds.minY) else {
            card.place(at: CGPoint(x: bounds.midX - width / 2, y: top), proposal: ProposedViewSize(width: width, height: height))
            pointer.place(at: CGPoint(x: bounds.midX, y: top), anchor: .center, proposal: .unspecified)
            return
        }
        let roomBelow = bottom - (anchor.maxY + gap), roomAbove = (anchor.minY - gap) - top
        let below = roomBelow >= height || roomBelow >= roomAbove
        let y = min(max(below ? anchor.maxY + gap : anchor.minY - gap - height, top), max(top, bottom - height))
        let x = min(max(anchor.midX - width / 2, bounds.minX + margin), bounds.maxX - margin - width)
        card.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: width, height: height))
        // Kept clear of the rounded corners.
        let pointerX = min(max(anchor.midX, x + 28), x + width - 28)
        pointer.place(at: CGPoint(x: pointerX, y: below ? y : y + height), anchor: .center, proposal: .unspecified)
    }
}

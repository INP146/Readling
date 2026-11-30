import SwiftUI
import UIKit

@MainActor
struct ReadingSurface: UIViewRepresentable {
    var chapter: ReaderChapter
    var layout: ReaderLayout
    var palette: ReaderPalette
    var initialOffset: Int
    var jump: JumpRequest?
    /// Saved words in this chapter, drawn with a dotted underline.
    var markedRanges: [NSRange]
    /// Points per second while auto reading; nil when not scrolling by itself.
    var autoScrollSpeed: Double?
    var onPosition: (_ offset: Int, _ fraction: Double) -> Void
    var onTapBlank: () -> Void
    var onScroll: () -> Void
    /// The selection settled on a word or phrase; long press and double tap both select.
    var onLookup: (ReadingSelection) -> Void
    /// The selection went away.
    var onDeselect: () -> Void
    var onSave: (ReadingSelection) -> Void
    /// True while the lookup card is up; the looked-up text stays selected until it closes, and like the toolbars,
    /// the card turns taps into closing it.
    var lookingUp = false
    /// False while the toolbars are up: taps only dismiss them, and words can't be looked up or selected.
    var interactive = true
    /// Auto reading reached the end of the chapter.
    var onReachEnd: () -> Void = {}
    /// Where the book's image files are; without it pictures are left out.
    var resources: URL?
    /// A link was tapped; the argument is its target as stored in the chapter.
    var onTapLink: (String) -> Void = { _ in }
    /// The chapters before and after, shown above and below this one so scrolling runs on into them.
    var previousChapter: ReaderChapter?
    var nextChapter: ReaderChapter?
    /// Forms of the saved words, for marking them in the neighbouring chapters as they will be marked once open.
    var learningForms: Set<String> = []
    /// The reader scrolled on into a neighbouring chapter, which now fills the screen; true for the next one.
    /// It opens the way `go(to:atEnd:)` does: the next at its start, the previous at its end.
    var onTurnChapter: (_ forward: Bool) -> Void = { _ in }

    nonisolated private static let wordPattern = try! NSRegularExpression(pattern: #"[A-Za-z]+(?:['’‐‑-][A-Za-z]+)*"#)

    nonisolated static func englishWordRanges(in string: String) -> [NSRange] {
        wordPattern.matches(in: string, range: NSRange(location: 0, length: (string as NSString).length)).map(\.range)
    }

    /// The exact string the view displays is chapter.text, so stored offsets never drift.
    /// `width` is the width the text is laid out in; tables choose their layout by it, and without it are stacked.
    static func attributedText(for chapter: ReaderChapter, size: CGFloat, layout: ReaderLayout = ReaderLayout(),
                               ink: UIColor = .readerInk, accent: UIColor = .readerAccent, resources: URL? = nil,
                               width: CGFloat? = nil) -> NSAttributedString {
        let result = NSMutableAttributedString(string: chapter.text)
        let full = NSRange(location: 0, length: result.length)
        let face = layout.typeface
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = layout.lineSpacing
        paragraph.paragraphSpacing = size * layout.paragraphSpacing
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.hyphenationFactor = 0.2
        paragraph.baseWritingDirection = .leftToRight
        result.addAttributes([.font: ReaderTypography.font(face, size: size), .foregroundColor: ink,
                              .paragraphStyle: paragraph, .accessibilitySpeechLanguage: "en-US"], range: full)
        let text = chapter.text as NSString
        let runs = chapter.styles.filter { $0.location >= 0 && $0.length > 0 && NSMaxRange($0.range) <= result.length }

        /// Changes the font of a range, keeping its traits.
        func restyle(_ range: NSRange, _ change: (UIFont) -> UIFont) {
            result.enumerateAttribute(.font, in: range) { value, part, _ in
                if let font = value as? UIFont { result.addAttribute(.font, value: change(font), range: part) }
            }
        }
        /// Changes the paragraph style of every paragraph a range touches.
        func adjust(_ range: NSRange, _ change: (NSMutableParagraphStyle) -> Void) {
            result.enumerateAttribute(.paragraphStyle, in: text.paragraphRange(for: range)) { value, part, _ in
                let style = NSMutableParagraphStyle()
                style.setParagraphStyle((value as? NSParagraphStyle) ?? paragraph)
                change(style)
                result.addAttribute(.paragraphStyle, value: style, range: part)
            }
        }

        /// Whether the attachment at a run is all its paragraph holds; such a picture or formula stands as a block.
        func standsAlone(_ run: TextStyleRun) -> Bool {
            text.substring(with: text.paragraphRange(for: run.range)).allSatisfy { $0 == "\u{FFFC}" || $0 == "\n" }
        }

        // Inline styles and headings first; the paragraph-level ones below adjust the paragraph styles they leave.
        for run in runs {
            switch run.style {
            case .italic, .bold:
                let trait: UIFontDescriptor.SymbolicTraits = run.style == .italic ? .traitItalic : .traitBold
                restyle(run.range) { font in
                    let traits = font.fontDescriptor.symbolicTraits.union(trait).intersection([.traitItalic, .traitBold])
                    return ReaderTypography.font(face, size: font.pointSize, traits: traits)
                }
            case .sup, .sub:
                restyle(run.range) { UIFont(descriptor: $0.fontDescriptor, size: $0.pointSize * 0.72) }
                result.addAttribute(.baselineOffset, value: run.style == .sup ? size * 0.34 : -size * 0.14, range: run.range)
            case .code:
                result.addAttribute(.font, value: UIFont.monospacedSystemFont(ofSize: size * 0.88, weight: .regular), range: run.range)
            case .strike:
                result.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: run.range)
            case .link:
                guard let target = run.value else { continue }
                result.addAttributes([.foregroundColor: accent, .readerLink: target], range: run.range)
            case .image:
                guard let resources, let file = run.value else { continue }
                result.addAttribute(.attachment, value: ReaderImageAttachment(url: resources.appendingPathComponent(file), alt: run.alt), range: run.range)
            case .math:
                guard let latex = run.value else { continue }
                // The formula takes the size of the text around it (a superscript's formula is small too).
                let font = result.attribute(.font, at: run.location, effectiveRange: nil) as? UIFont
                result.addAttribute(.attachment, value: ReaderMathAttachment(latex: latex, pointSize: font?.pointSize ?? size, color: ink,
                                                                             typeface: face, display: standsAlone(run)), range: run.range)
            case .rule:
                result.addAttribute(.attachment, value: ReaderRuleAttachment(color: ink, pointSize: size), range: run.range)
            case .heading:
                // Headings found in plain text have no level and keep the size they always had.
                let scale: CGFloat = switch run.value { case "1": 1.4; case "2": 1.25; case "3": 1.12; case nil: 1.25; default: 1.0 }
                let heading = NSMutableParagraphStyle()
                heading.setParagraphStyle(paragraph)
                heading.paragraphSpacingBefore = run.location == 0 ? 0 : size
                heading.paragraphSpacing = max(size, paragraph.paragraphSpacing)
                heading.hyphenationFactor = 0
                result.addAttribute(.font, value: ReaderTypography.font(face, size: size * scale, traits: .traitBold), range: run.range)
                result.addAttribute(.paragraphStyle, value: heading, range: text.paragraphRange(for: run.range))
            case .quote, .list, .center, .table:
                break
            }
        }
        for run in runs {
            switch run.style {
            case .quote: adjust(run.range) { $0.firstLineHeadIndent += 22; $0.headIndent += 22 }
            case .list: adjust(run.range) { $0.firstLineHeadIndent += 20; $0.headIndent += 20; $0.paragraphSpacing = size * 0.25 }
            case .center: adjust(run.range) { $0.alignment = .center; $0.hyphenationFactor = 0 }
            case .image, .math, .rule:
                // A picture, formula or rule alone in its paragraph sits in the middle with no extra leading around it.
                guard standsAlone(run) else { continue }
                adjust(run.range) { $0.alignment = .center; $0.lineHeightMultiple = 1 }
            default: break
            }
        }
        // Tables last: they measure their cells as styled above and set the rows' paragraph styles whole.
        for run in runs where run.style == .table {
            ReaderTables.apply(run, to: result, size: size, width: width, base: paragraph)
        }
        return result
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ReadingStage {
        let stage = ReadingStage()
        let view = stage.textView
        view.isSelectable = true
        view.alwaysBounceVertical = true
        view.accessibilityIdentifier = "reading-text"
        view.accessibilityHint = "选中单词或词组即可查词；也可用辅助功能操作选择单词、查词或收藏。"
        view.delegate = context.coordinator
        context.coordinator.attach(to: stage)
        context.coordinator.update(self, in: view)
        return stage
    }

    func updateUIView(_ uiView: ReadingStage, context: Context) {
        context.coordinator.update(self, in: uiView.textView)
    }

    static func dismantleUIView(_ uiView: ReadingStage, coordinator: Coordinator) {
        coordinator.detach(from: uiView)
    }
}

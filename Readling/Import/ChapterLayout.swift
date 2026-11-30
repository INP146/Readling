import Foundation

enum ChapterLayout {
    /// TextKit lays out a whole chapter at once; keep each piece comfortably small.
    static let maximumLength = 60_000

    /// Splits long chapters at paragraph boundaries, keeping style runs aligned.
    static func split(_ chapter: ReaderChapter, maximumLength: Int = maximumLength) -> [ReaderChapter] {
        let text = chapter.text as NSString
        guard text.length > maximumLength else { return [chapter] }
        var ranges: [NSRange] = []
        var start = 0
        while start < text.length {
            var end = min(text.length, start + maximumLength)
            if end < text.length {
                let newline = text.range(of: "\n", options: .backwards, range: NSRange(location: start, length: end - start))
                if newline.location != NSNotFound, newline.location > start + maximumLength / 3 {
                    end = newline.location + 1
                } else {
                    let space = text.range(of: " ", options: .backwards, range: NSRange(location: start, length: end - start))
                    if space.location != NSNotFound, space.location > start { end = space.location + 1 }
                }
                end = text.rangeOfComposedCharacterSequence(at: end - 1).upperBound
            }
            ranges.append(NSRange(location: start, length: end - start))
            start = end
        }
        return ranges.enumerated().map { index, range in
            var piece = text.substring(with: range)
            while piece.hasSuffix("\n") { piece.removeLast() }
            let length = piece.utf16.count
            let styles = chapter.styles.compactMap { run -> TextStyleRun? in
                let overlap = NSIntersectionRange(run.range, range)
                guard overlap.length > 0 else { return nil }
                var part = run
                part.location = overlap.location - range.location
                part.length = overlap.length
                if run.style == .table, overlap.location > run.location {
                    // The rows before the cut went to the previous piece; one paragraph is one row.
                    let skipped = text.substring(with: NSRange(location: run.location, length: overlap.location - run.location))
                        .reduce(0) { $0 + ($1 == "\n" ? 1 : 0) }
                    part.value = TableShape(rows: Array(TableShape(run.value).rows.dropFirst(skipped))).value
                }
                return part
            }
            // An anchor belongs to the piece that holds its first character.
            let anchors = chapter.anchors.compactMapValues { offset -> Int? in
                let last = index == ranges.count - 1
                guard offset >= range.location, offset < NSMaxRange(range) || (last && offset == NSMaxRange(range)) else { return nil }
                return min(offset - range.location, length)
            }
            return ReaderChapter(id: "\(chapter.id)#\(index + 1)", title: "\(chapter.title)（\(index + 1)/\(ranges.count)）",
                                 text: piece, styles: styles.compactMap { run in
                                     // A run may cover the newlines trimmed off the piece's end (a table's does).
                                     var run = run
                                     run.length = min(run.length, length - run.location)
                                     return run.length > 0 ? run : nil
                                 },
                                 source: chapter.source, anchors: anchors)
        }
    }
}

enum PlainTextLayout {
    private static let chapterHeading = try! NSRegularExpression(
        pattern: #"^(chapter|book|part|letter|stave|canto|volume)\s+([0-9]+|[ivxlcdm]+|(twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)(-[a-z]+)?|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|first|second|third|fourth|fifth|last)\b[.:]?.{0,60}$"#,
        options: [.caseInsensitive])

    static func chapters(from source: String) throws -> [ReaderChapter] {
        let text = stripGutenbergBoilerplate(source)
        let paragraphs = try self.paragraphs(text)
        guard !paragraphs.isEmpty else { return [] }

        // Chapter headings such as "CHAPTER I." with an optional short subtitle line.
        // A table of contents is one long block of heading-like lines, so headings
        // are limited to a line or two.
        var starts: [(index: Int, title: String, paragraphs: Int)] = []
        for (index, paragraph) in paragraphs.enumerated() where paragraph.utf16.count <= 120 {
            let lines = paragraph.components(separatedBy: ChapterTextBuilder.lineSeparator).map(cleanLabel)
            guard lines.count <= 2, let first = lines.first,
                  chapterHeading.firstMatch(in: first, range: NSRange(location: 0, length: first.utf16.count)) != nil else { continue }
            var title = lines.joined(separator: " · ")
            var used = 1
            if lines.count == 1, index + 1 < paragraphs.count {
                let next = paragraphs[index + 1]
                if next.count <= 60, !next.contains(ChapterTextBuilder.lineSeparator),
                   next.rangeOfCharacter(from: CharacterSet(charactersIn: ",;?!“”\"")) == nil {
                    title += " · " + cleanLabel(next)
                    used = 2
                }
            }
            starts.append((index, title, used))
        }

        var chapters: [ReaderChapter] = []
        func make(_ slice: ArraySlice<String>, title: String, headingCount: Int) {
            var builder = ChapterTextBuilder()
            for (offset, paragraph) in slice.enumerated() {
                if offset < headingCount { builder.push(.heading) }
                for (lineIndex, line) in paragraph.components(separatedBy: ChapterTextBuilder.lineSeparator).enumerated() {
                    if lineIndex > 0 { builder.lineBreak() }
                    builder.append(line)
                }
                if offset < headingCount { builder.pop(.heading) }
                builder.paragraphBreak()
            }
            let result = builder.finish()
            guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            chapters.append(ReaderChapter(id: "text-\(chapters.count + 1)", title: title, text: result.text, styles: result.styles))
        }

        if starts.count >= 2 {
            if starts[0].index > 0 {
                let opening = paragraphs[..<starts[0].index]
                if opening.reduce(0, { $0 + $1.count }) > 200 { make(opening, title: "开篇", headingCount: 0) }
            }
            for (number, start) in starts.enumerated() {
                let end = number + 1 < starts.count ? starts[number + 1].index : paragraphs.count
                make(paragraphs[start.index..<end], title: start.title, headingCount: start.paragraphs)
            }
        } else {
            make(paragraphs[...], title: "正文", headingCount: 0)
        }
        let split = chapters.flatMap { ChapterLayout.split($0) }
        // Untitled long text reads better as numbered parts than "正文（3/12）".
        if starts.count < 2 && split.count > 1 {
            return split.enumerated().map { index, chapter in
                var chapter = chapter
                chapter.title = "第 \(index + 1) 部分"
                return chapter
            }
        }
        return split
    }

    /// Hard-wrapped files (Project Gutenberg) separate paragraphs with blank
    /// lines; others use one paragraph per line. Short wrapped lines are verse.
    static func paragraphs(_ text: String) throws -> [String] {
        let lines = text.components(separatedBy: "\n")
        let blank = lines.filter { $0.trimmingCharacters(in: .whitespaces).isEmpty }.count
        let hardWrapped = blank * 6 >= lines.count && lines.count > 3
        guard hardWrapped else {
            return lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        var result: [String] = []
        var block: [String] = []
        func flush() {
            guard !block.isEmpty else { return }
            let verse = block.count > 1 && block.allSatisfy { $0.count < 48 }
                || block.contains { $0.hasPrefix("  ") }
            let trimmed = block.map { $0.trimmingCharacters(in: .whitespaces) }
            result.append(trimmed.joined(separator: verse ? ChapterTextBuilder.lineSeparator : " "))
            block = []
        }
        for (index, line) in lines.enumerated() {
            if index % 4_096 == 0 { try Task.checkCancellation() }
            if line.trimmingCharacters(in: .whitespaces).isEmpty { flush() } else { block.append(line) }
        }
        flush()
        return result
    }

    static func cleanLabel(_ text: String) -> String {
        String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(200))
    }

    static func stripGutenbergBoilerplate(_ text: String) -> String {
        var result = text
        if let start = result.range(of: "*** START OF", options: .caseInsensitive),
           let lineEnd = result[start.upperBound...].firstIndex(of: "\n") {
            result = String(result[result.index(after: lineEnd)...])
        }
        if let end = result.range(of: "*** END OF", options: [.caseInsensitive, .backwards]) {
            result = String(result[..<end.lowerBound])
        }
        return result
    }
}

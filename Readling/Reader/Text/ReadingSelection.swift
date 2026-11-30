import SwiftUI
import UIKit

/// What the reader picked: a selected word or phrase, with its sentence.
/// Offsets use UTF-16 positions in ReaderChapter.text.
struct ReadingSelection: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var sentence: String
    var offset: Int
    var length: Int
    /// Where the text sits on screen (window coordinates) when it was picked; the lookup bubble points at it.
    var anchor: CGRect?
}

extension ReadingSelection {
    var range: NSRange { NSRange(location: offset, length: length) }
}

struct JumpRequest: Equatable {
    let id = UUID()
    var offset: Int
    var highlight: Bool
}

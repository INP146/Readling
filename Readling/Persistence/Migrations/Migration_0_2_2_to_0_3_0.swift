import Foundation

/// v0.2.2 → v0.3.0.
/// - Library: unchanged.
/// - Settings: unchanged.
/// - Rebuild every book's reading text: EPUBs are now read in a web view, one chapter per spine document, and
///   their text is the document's own (`DocumentText`); places and saved words are carried over by `TextRemap`.
///
/// This version's data changes go here (docs/data-versioning.md 3.3): convert source data from `V0_2_2` to
/// `V0_3_0` through `context`, and ask for `.content` to be rebuilt when import builds text differently. Keep the
/// list above up to date; it is what the release notes and the next reader go by.
enum Migration_0_2_2_to_0_3_0 {
    static let migration = Migration(from: "0.2.2", to: "0.3.0") { context in
        context.requestRebuild(.content)
    }
}

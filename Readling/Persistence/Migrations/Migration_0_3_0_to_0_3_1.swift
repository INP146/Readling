import Foundation

/// v0.3.0 → v0.3.1.
/// - Library: unchanged.
/// - Settings: unchanged.
/// - Reading text: not rebuilt.
///
/// This version's data changes go here (docs/data-versioning.md 3.3): convert source data from `V0_3_0` to
/// `V0_3_1` through `context`, and ask for `.content` to be rebuilt when import builds text differently. Keep the
/// list above up to date; it is what the release notes and the next reader go by.
enum Migration_0_3_0_to_0_3_1 {
    static let migration = Migration(from: "0.3.0", to: "0.3.1") { _ in }
}

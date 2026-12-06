import Foundation

/// The data v0.3.0 writes. Frozen once v0.3.0 is released (see docs/data-versioning.md).
///
/// Changes from v0.2.2: none yet.
///
/// To change a stored structure, replace its typealias with a copy of the struct from `V0_2_2` and change the
/// copy (list the change above). Never use the app's live models here: snapshots of released versions must not change.
enum V0_3_0 {
    typealias Library = V0_2_2.Library
    typealias Book = V0_2_2.Book
    typealias ChapterInfo = V0_2_2.ChapterInfo
    typealias Position = V0_2_2.Position
    typealias Passage = V0_2_2.Passage
    static let settingsKeys = V0_2_2.settingsKeys
}

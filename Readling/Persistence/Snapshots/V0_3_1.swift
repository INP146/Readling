import Foundation

/// The data v0.3.1 writes. Frozen once v0.3.1 is released (see docs/data-versioning.md).
///
/// Changes from v0.3.0: none yet.
///
/// To change a stored structure, replace its typealias with a copy of the struct from `V0_3_0` and change the
/// copy (list the change above). Never use the app's live models here: snapshots of released versions must not change.
enum V0_3_1 {
    typealias Library = V0_3_0.Library
    typealias Book = V0_3_0.Book
    typealias ChapterInfo = V0_3_0.ChapterInfo
    typealias Position = V0_3_0.Position
    typealias Passage = V0_3_0.Passage
    static let settingsKeys = V0_3_0.settingsKeys
}

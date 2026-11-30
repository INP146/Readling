import SwiftUI
import UIKit

/// Briefly highlights a jumped-to word.
@MainActor
final class WordFlash {
    private var range: NSRange?
    private weak var storage: NSTextStorage?
    private var task: Task<Void, Never>?

    /// The highlight fades after a moment.
    func show(_ range: NSRange, in storage: NSTextStorage) {
        guard NSMaxRange(range) <= storage.length else { return }
        cancel()
        self.range = range
        self.storage = storage
        storage.addAttribute(.backgroundColor, value: UIColor.readerHighlight, range: range)
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            self?.cancel()
        }
    }

    /// Removes the highlight now.
    func cancel() {
        task?.cancel()
        task = nil
        if let range, let storage, NSMaxRange(range) <= storage.length {
            storage.removeAttribute(.backgroundColor, range: range)
        }
        forget()
    }

    /// The text was replaced, so the old range no longer means anything.
    func forget() {
        range = nil
        storage = nil
    }
}

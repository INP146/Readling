import SwiftUI
import UIKit

/// Separates a quick tap from a press that became a native selection, or a tap that dismisses one.
@MainActor
struct TapFilter {
    private var beganAt: TimeInterval = 0
    private(set) var beganWithSelection = false

    mutating func began(_ touch: UITouch, in view: UITextView) {
        beganAt = touch.timestamp
        beganWithSelection = view.selectedRange.length > 0
    }

    var isQuick: Bool { ProcessInfo.processInfo.systemUptime - beganAt < 0.35 }
}

/// Holds a tap's action for the double-tap interval, so a double tap selects a word without also toggling the toolbars.
@MainActor
final class DeferredTap {
    private var task: Task<Void, Never>?
    private var interruptedAt: TimeInterval?

    /// A touch landed while a tap was waiting: that tap and the one now starting are a double tap.
    func touchBegan() {
        guard task != nil else { return }
        cancel()
        interruptedAt = ProcessInfo.processInfo.systemUptime
    }

    func run(_ action: @escaping @MainActor () -> Void) {
        if let interruptedAt, ProcessInfo.processInfo.systemUptime - interruptedAt < 0.5 {
            self.interruptedAt = nil // The second tap of a double tap.
            return
        }
        interruptedAt = nil
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.task = nil
            action()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

import SwiftUI
import UIKit

/// Looks up the native selection once per gesture. Dragging a handle reports the selection once, as it lets go, but
/// a long press that slides on reports every word it passes and adjusts the selection once more just after the lift,
/// so a selection made under a finger is looked up when it lifts and the selection has stopped changing.
/// A long press that slides on selects whole words, as elsewhere in iOS, but on a read-only text view the adjustment
/// after the lift cuts the selection down to the character under the finger ("as she co" for the "as she could" it
/// showed), so the selection the finger last saw is put back; dragging a handle afterwards still selects by character.
/// A finger that starts dragging while a card is open (most likely a handle) closes the card but keeps the selection.
@MainActor
final class SelectionLookup {
    /// Add to the view the selecting touches land in.
    let fingers = FingerWatch()
    var look: (ReadingSelection, UITextView) -> Void = { _, _ in }
    /// The selection went away.
    var clear: () -> Void = {}
    private weak var view: UITextView?
    private var pending = false
    private var settle: Task<Void, Never>?
    /// The last selection reported while a finger was down: whole words.
    private var held: NSRange?
    /// Putting `held` back, which reports a change of its own.
    private var restoring = false
    /// A card is showing this selection.
    private var showing = false
    /// The card was closed for a drag, so its closing must not let go of the selection.
    private var hidden = false

    init() {
        fingers.onMove = { [weak self] in
            guard let self, self.showing, let view = self.view, view.selectedRange.length > 0 else { return }
            self.showing = false
            self.hidden = true
            self.pending = true
            self.settle?.cancel()
            self.settle = nil
            self.clear()
        }
        fingers.onLift = { [weak self] in
            guard let self, self.pending else { return }
            self.pending = false
            self.lookUpWhenSettled()
        }
    }

    func changed(in view: UITextView) {
        guard !restoring else { return }
        guard view.selectedRange.length > 0 else {
            guard self.view === view else { return }
            self.view = nil
            cancel()
            showing = false
            hidden = false
            clear()
            return
        }
        if self.view !== view { held = nil }
        self.view = view
        if fingers.touching {
            pending = true
            held = view.selectedRange
            settle?.cancel()
        } else if settle != nil || pending {
            putBackHeld(in: view) // Straight away, so the selection doesn't flicker; once more as it's looked up.
            lookUpWhenSettled()
        } else {
            lookUp()
        }
    }

    /// The card closed: lets go of the selection it showed, unless it only closed for a drag.
    func cardClosed() {
        if hidden { hidden = false } else { dismiss() }
    }

    /// The card closed some other way: lets go of the selection it showed.
    func dismiss() {
        cancel()
        showing = false
        hidden = false
        guard let view else { return }
        self.view = nil
        if view.selectedRange.length > 0 { view.selectedRange = NSRange(location: 0, length: 0) }
    }

    /// Lets go of the selection and closes its card.
    func deselect() {
        guard view != nil else { return }
        dismiss()
        clear()
    }

    func cancel() {
        pending = false
        held = nil
        settle?.cancel()
        settle = nil
    }

    private func putBackHeld(in view: UITextView) {
        guard let held, view.selectedRange != held, NSMaxRange(held) <= view.textStorage.length else { return }
        restoring = true
        view.selectedRange = held
        restoring = false
    }

    private func lookUpWhenSettled() {
        settle?.cancel()
        settle = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, let self else { return }
            self.settle = nil
            self.lookUp()
        }
    }

    private func lookUp() {
        guard let view else { return }
        putBackHeld(in: view)
        held = nil
        guard let value = ReaderTextTools.selection(for: view.selectedRange, in: view) else { return }
        showing = true
        hidden = false // Showing again before SwiftUI saw the card close: there is no closing left to skip.
        look(value, view)
    }
}

/// Follows fingers without taking part in any gesture: it never recognizes, and nothing prevents it from watching.
final class FingerWatch: UIGestureRecognizer {
    /// Once per gesture, when a finger has moved past a tap's slop.
    var onMove: () -> Void = {}
    var onLift: () -> Void = {}
    private(set) var touching = false
    private var start: CGPoint?
    private var moved = false

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if !touching { start = touches.first?.location(in: nil) }
        touching = true
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard !moved, let start, let point = touches.first?.location(in: nil),
              hypot(point.x - start.x, point.y - start.y) > 10 else { return }
        moved = true
        onMove()
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lifted(touches, event) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lifted(touches, event) }

    private func lifted(_ touches: Set<UITouch>, _ event: UIEvent) {
        let down = (event.touches(for: self) ?? []).subtracting(touches).contains { $0.phase != .ended && $0.phase != .cancelled }
        guard !down else { return }
        touching = false
        start = nil
        moved = false
        state = .failed
        onLift()
    }

    override func reset() {
        super.reset()
        touching = false
        start = nil
        moved = false
    }
}

import UIKit

/// Looks up a web page's selection once per gesture, as `SelectionLookup` does for text views: the page reports every
/// change of its selection, and a selection made under a finger (a long press, one that slides on over more words, a
/// handle being dragged) is looked up when the finger lifts and the selection has stopped changing.
/// A finger that starts dragging while a card is open (most likely a handle) closes the card but keeps the selection.
@MainActor
final class WebSelectionLookup {
    /// Add to a view the selecting touches pass through.
    let fingers = FingerWatch()
    var look: (ReadingSelection) -> Void = { _ in }
    /// The selection went away, or its card closes for a drag.
    var clear: () -> Void = {}
    /// Takes the selection off the page.
    var unselect: () -> Void = {}
    /// What the page has selected, as it last reported.
    private var latest: ReadingSelection?
    private var pending = false
    private var settle: Task<Void, Never>?
    /// A card is showing this selection.
    private var showing = false
    /// The card was closed for a drag, so its closing must not let go of the selection.
    private var hidden = false

    init() {
        fingers.onMove = { [weak self] in
            guard let self, self.showing, self.latest != nil else { return }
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

    /// The page's selection changed to this.
    func changed(_ selection: ReadingSelection) {
        latest = selection
        if fingers.touching {
            pending = true
            settle?.cancel()
            settle = nil
        } else {
            // The page's report trails the finger: one more may be on its way.
            lookUpWhenSettled()
        }
    }

    /// The page says nothing is selected any more.
    func gone() {
        guard latest != nil else { return }
        latest = nil
        cancel()
        showing = false
        hidden = false
        clear()
    }

    /// The card closed: lets go of the selection it showed, unless it only closed for a drag.
    func cardClosed() {
        if hidden { hidden = false } else { dismiss() }
    }

    /// Lets go of the selection without a word to the card, which closes some other way.
    func dismiss() {
        cancel()
        showing = false
        hidden = false
        guard latest != nil else { return }
        latest = nil
        unselect()
    }

    func cancel() {
        pending = false
        settle?.cancel()
        settle = nil
    }

    private func lookUpWhenSettled() {
        settle?.cancel()
        settle = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled, let self else { return }
            self.settle = nil
            guard let latest = self.latest else { return }
            self.showing = true
            self.hidden = false // Showing again before SwiftUI saw the card close: there is no closing left to skip.
            self.look(latest)
        }
    }
}

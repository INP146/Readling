import UIKit

/// Turns pages, whatever they show: curl and slide through a UIPageViewController, cover and no animation by hand,
/// with fast overlapping swipes, taps at the edges and queued turns kept in order. Subclasses say what a page's
/// neighbours are and follow the pages it arrives at; the text pager (`PagerController`) and the web pager
/// (`WebPagerController`) share all of this.
@MainActor
class PageTurningController: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    let turnStyle: PageTurn
    private(set) var pager: UIPageViewController?
    /// Cover and no-animation modes show one page here and animate by hand.
    let host = UIView()
    private var hosted: UIViewController?
    /// The page reading is on.
    private(set) var currentPage: UIViewController?
    /// Cover mode's slide in flight; a new turn skips it to the end rather than waiting.
    private var hostedTurn: UIViewPropertyAnimator?
    /// Our own animated turn in the pager, until it lands.
    private var ownTurn: Int?
    private var turnSerial = 0
    /// Swiped curl turns in flight. Curl lets fast swipes overlap, pairing each start with a finish.
    private var swipesInFlight = 0
    private var lastSwipeEvent: CFTimeInterval = 0
    /// Turns asked for while the pager was busy: + forward, − back.
    private var queuedTurns = 0
    /// Runs queued turns once the pager lets them.
    private var drain: Task<Void, Never>?

    init(turnStyle: PageTurn) {
        self.turnStyle = turnStyle
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: For subclasses

    /// The page after (or before) one; nil past either end of the book, or when it can't be had yet.
    func page(beside page: UIViewController, forward: Bool) -> UIViewController? { nil }

    /// Reading moved to `page`.
    func arrived(at page: UIViewController) {}

    /// A turn is starting, by swipe, tap or auto reading.
    func willTurn() {}

    /// A turn past the first or last page of the book.
    func reachedBoundary(forward: Bool) {}

    /// Turns have landed and nothing moves.
    func turnsSettled() {}

    /// Sets up the pager or the host; call from `viewDidLoad`.
    func setUpTurning() {
        if turnStyle == .curl || turnStyle == .slide {
            let pager = UIPageViewController(transitionStyle: turnStyle == .curl ? .pageCurl : .scroll,
                                             navigationOrientation: .horizontal,
                                             options: turnStyle == .curl ? [.spineLocation: UIPageViewController.SpineLocation.min.rawValue] : nil)
            pager.isDoubleSided = false
            pager.dataSource = self
            pager.delegate = self
            // Taps are ours: edges turn pages, the middle shows the toolbars.
            pager.gestureRecognizers.filter { $0 is UITapGestureRecognizer }.forEach { $0.isEnabled = false }
            addChild(pager)
            pager.view.frame = view.bounds
            pager.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(pager.view)
            pager.didMove(toParent: self)
            self.pager = pager
        } else {
            host.frame = view.bounds
            host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.clipsToBounds = true
            view.addSubview(host)
            for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
                let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
                swipe.direction = direction
                host.addGestureRecognizer(swipe)
            }
        }
    }

    // MARK: Turning

    /// Whether the pager mustn't be driven: a turn is moving or a finger is on it. Setting its pages then strands a
    /// page on top of all later ones (curl) or loses the turn's completion (scroll). `tapping` leaves out the finger
    /// whose tap is asking, which is lifting.
    func pagerBusy(tapping: Bool = false) -> Bool {
        guard let pager else { return false }
        if ownTurn != nil { return true }
        if swipesInFlight > 0 {
            if CACurrentMediaTime() - lastSwipeEvent < 2 { return true }
            swipesInFlight = 0 // A finish UIKit never delivered must not freeze the pages.
        }
        if let scroll = pagerScroll {
            return scroll.isDragging || scroll.isDecelerating || (!tapping && scroll.isTracking)
        }
        return pager.gestureRecognizers.contains { $0.state == .began || $0.state == .changed }
    }

    /// A scroll-style pager's own scroll view. Its transition callbacks don't pair up the way curl's do, so whether
    /// a swipe is still moving is read from here instead.
    private var pagerScroll: UIScrollView? {
        pager?.view.subviews.first { $0 is UIScrollView } as? UIScrollView
    }

    /// Forgets turns asked for and not yet made, e.g. when jumping elsewhere.
    func cancelQueuedTurns() { queuedTurns = 0 }

    /// After a turn, once nothing is moving: follows the pager to the page it shows, lets the subclass tidy up and
    /// runs turns asked for meanwhile. Never from inside the pager's own callbacks.
    private func settle() {
        Task { @MainActor [weak self] in
            guard let self, !self.pagerBusy() else { return }
            // Scroll-style pagers fold overlapping swipes together without reporting each one.
            if let shown = self.pager?.viewControllers?.first, shown !== self.currentPage {
                self.arrive(at: shown)
            }
            self.turnsSettled()
            self.runQueuedTurns()
        }
    }

    func turn(forward: Bool, tapping: Bool = false) {
        guard let currentPage else { return }
        finishHostedTurn()
        guard !pagerBusy(tapping: tapping) else { queueTurn(forward: forward); return }
        if let next = page(beside: currentPage, forward: forward) {
            willTurn()
            show(next, forward: forward, animated: turnStyle != .none)
        } else {
            queuedTurns = 0
            reachedBoundary(forward: forward)
        }
    }

    private func queueTurn(forward: Bool) {
        queuedTurns = max(-2, min(2, queuedTurns + (forward ? 1 : -1)))
        guard drain == nil else { return }
        // Polled rather than left to pager callbacks, which don't all arrive when swipes overlap.
        drain = Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(for: .milliseconds(80))
                guard let self else { return }
                self.runQueuedTurns()
                if self.queuedTurns == 0 { self.drain = nil; return }
            }
        }
    }

    private func runQueuedTurns() {
        while queuedTurns != 0, !pagerBusy() {
            let forward = queuedTurns > 0
            queuedTurns += forward ? -1 : 1
            turn(forward: forward)
        }
    }

    /// Puts `next` on screen and makes it current.
    func show(_ next: UIViewController, forward: Bool, animated: Bool) {
        if let pager {
            turnSerial += 1
            let serial = turnSerial
            if animated {
                ownTurn = serial
                pager.view.isUserInteractionEnabled = false // No swipe may start until this turn lands; taps still reach us.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1.5))
                    self?.landed(serial, on: next) // In case UIKit never reports back.
                }
            }
            pager.setViewControllers([next], direction: forward ? .forward : .reverse, animated: animated) { [weak self] _ in
                // Not from inside the pager's own completion.
                if animated { Task { @MainActor in self?.landed(serial, on: next) } }
            }
        } else {
            showHosted(next, forward: forward, animated: animated)
        }
        arrive(at: next)
    }

    /// Our own animated turn to `page` finished, or was given up on.
    private func landed(_ serial: Int, on page: UIViewController) {
        guard ownTurn == serial, let pager else { return }
        ownTurn = nil
        // Scroll-style pagers keep stale neighbours after an animated set.
        if turnStyle == .slide, pager.viewControllers?.first === page {
            pager.setViewControllers([page], direction: .forward, animated: false)
        }
        pager.view.isUserInteractionEnabled = true
        settle()
    }

    private func arrive(at page: UIViewController) {
        currentPage = page
        arrived(at: page)
    }

    private func showHosted(_ next: UIViewController, forward: Bool, animated: Bool) {
        finishHostedTurn()
        let old = hosted
        guard old !== next else { return }
        addChild(next)
        next.view.frame = host.bounds
        next.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hosted = next
        let finish = { [weak self] in
            old?.willMove(toParent: nil)
            old?.view.removeFromSuperview()
            old?.removeFromParent()
            next.didMove(toParent: self)
            if old != nil { self?.turnsSettled() }
        }
        guard animated, let old else {
            host.addSubview(next.view)
            finish()
            return
        }
        // Cover: the top page slides away to reveal the next, or slides back in over the current one.
        let width = host.bounds.width
        let moving = forward ? old.view! : next.view!
        if forward { host.insertSubview(next.view, belowSubview: old.view) } else { host.addSubview(next.view) }
        moving.layer.shadowColor = UIColor.black.cgColor
        moving.layer.shadowOpacity = 0.25
        moving.layer.shadowRadius = 8
        moving.layer.shadowOffset = CGSize(width: 2, height: 0)
        if !forward { moving.frame.origin.x = -width }
        let slide = UIViewPropertyAnimator(duration: 0.3, curve: .easeOut) { moving.frame.origin.x = forward ? -width : 0 }
        slide.addCompletion { [weak self] _ in
            moving.layer.shadowOpacity = 0
            moving.frame.origin.x = 0
            finish()
            if self?.hostedTurn === slide { self?.hostedTurn = nil }
        }
        hostedTurn = slide
        slide.startAnimation()
    }

    /// Jumps the cover slide in flight to its end; its completion runs before this returns.
    func finishHostedTurn() {
        guard let slide = hostedTurn else { return }
        hostedTurn = nil
        guard slide.state == .active else { return }
        slide.stopAnimation(false)
        slide.finishAnimation(at: .end)
    }

    @objc private func swiped(_ gesture: UISwipeGestureRecognizer) {
        turn(forward: gesture.direction == .left)
    }

    // MARK: UIPageViewController

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        page(beside: viewController, forward: false)
    }

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        page(beside: viewController, forward: true)
    }

    func pageViewController(_ pageViewController: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
        if turnStyle == .curl {
            swipesInFlight += 1
            lastSwipeEvent = CACurrentMediaTime()
        }
        willTurn()
    }

    func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        if completed, let page = pageViewController.viewControllers?.first { arrive(at: page) }
        if turnStyle == .curl {
            swipesInFlight = max(0, swipesInFlight - 1)
            lastSwipeEvent = CACurrentMediaTime()
        }
        settle()
    }
}

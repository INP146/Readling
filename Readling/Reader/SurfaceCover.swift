import SwiftUI
import UIKit

/// A picture of the reader as it was, laid over it while a rebuilt surface (another way of turning pages) lays out its
/// first page, so the change doesn't flash the bare paper. Taken from the render server, so web pages are in it too.
struct SurfaceCover: Identifiable {
    let id = UUID()
    /// The surface that takes over; the cover goes once that one reports its place.
    let turn: PageTurn
    fileprivate let picture: UIView
    fileprivate weak var host: UIView?
}

/// Finds the view the reader is hosted in, to take its picture.
@MainActor final class SurfaceCoverSource {
    fileprivate weak var probe: UIView?

    /// The reader as it is on screen now (before the change is drawn), or nil when it isn't on screen.
    func cover(for turn: PageTurn) -> SurfaceCover? {
        var responder: UIResponder? = probe
        while let next = responder, !(next is UIViewController) { responder = next.next }
        guard let host = (responder as? UIViewController)?.view, host.window != nil,
              let picture = host.snapshotView(afterScreenUpdates: false) else { return nil }
        return SurfaceCover(turn: turn, picture: picture, host: host)
    }
}

/// Placed anywhere in the reader, so its source can find the hosting view.
struct SurfaceCoverProbe: UIViewRepresentable {
    let source: SurfaceCoverSource

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        source.probe = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { source.probe = view }
}

/// Shows a cover's picture exactly where the reader was.
struct SurfaceCoverView: UIViewRepresentable {
    let cover: SurfaceCover

    func makeUIView(context: Context) -> CoverView {
        let view = CoverView()
        view.isUserInteractionEnabled = false
        view.show(cover)
        return view
    }

    func updateUIView(_ view: CoverView, context: Context) { view.show(cover) }

    final class CoverView: UIView {
        private var cover: SurfaceCover?

        func show(_ cover: SurfaceCover) {
            guard cover.id != self.cover?.id else { return }
            self.cover?.picture.removeFromSuperview()
            self.cover = cover
            addSubview(cover.picture)
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let cover else { return }
            if let host = cover.host, host.window != nil, window != nil {
                cover.picture.frame = host.convert(host.bounds, to: self)
            } else {
                cover.picture.frame = bounds
            }
        }
    }
}

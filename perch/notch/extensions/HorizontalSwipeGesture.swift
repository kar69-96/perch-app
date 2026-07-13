//
//  HorizontalSwipeGesture.swift
//  notch
//
//  A discrete two-finger horizontal swipe over a view — one flick, one event.
//
//  SwiftUI's `DragGesture` never sees a trackpad swipe (there is no button
//  down), so paging by swipe has to read the raw `scrollWheel` stream the way
//  AppKit's own swipe-to-navigate does: accumulate the horizontal delta, fire
//  once when it passes the threshold, and stay quiet for the rest of that
//  gesture — including its momentum tail — so a single flick can't page twice.
//

import AppKit
import SwiftUI

/// Which way the fingers went. The names describe the gesture, not the page:
/// what a swipe *means* is the caller's to decide.
enum HorizontalSwipeDirection {
    /// Fingers moved left (negative `scrollingDeltaX`) — conventionally "next".
    case left
    /// Fingers moved right — conventionally "back".
    case right
}

extension View {
    /// Fires once per two-finger horizontal swipe over this view.
    ///
    /// Vertical scrolling is ignored (the swipe must dominate its axis), so a
    /// view that also scrolls its own content keeps working. Pass
    /// `isEnabled: false` to stand the gesture down without tearing the view
    /// hierarchy up and down.
    func horizontalSwipeGesture(
        isEnabled: Bool = true,
        threshold: CGFloat = 48,
        onSwipe: @escaping (HorizontalSwipeDirection) -> Void
    ) -> some View {
        background(
            HorizontalSwipeMonitor(
                isEnabled: isEnabled,
                threshold: threshold,
                onSwipe: onSwipe
            )
        )
    }
}

// MARK: - Scroll-event monitor

private struct HorizontalSwipeMonitor: NSViewRepresentable {
    let isEnabled: Bool
    let threshold: CGFloat
    let onSwipe: (HorizontalSwipeDirection) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.apply(isEnabled: isEnabled, threshold: threshold, onSwipe: onSwipe)
        context.coordinator.installMonitor(on: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.apply(isEnabled: isEnabled, threshold: threshold, onSwipe: onSwipe)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.removeMonitor()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator: NSObject {
        private var isEnabled = true
        private var threshold: CGFloat = 48
        private var onSwipe: (HorizontalSwipeDirection) -> Void = { _ in }

        private var monitor: Any?
        private weak var view: NSView?

        /// Signed horizontal distance travelled since this gesture began.
        private var accumulated: CGFloat = 0
        /// This gesture already paged — everything left in it (including the
        /// momentum tail a flick throws off) is ignored until it ends.
        private var didFire = false
        /// A mouse wheel sends no phases, so a gesture that never says "ended"
        /// is ended for us by silence.
        private var idleTask: Task<Void, Never>?

        /// Below this a "horizontal" delta is just noise on a vertical scroll.
        private let noiseThreshold: CGFloat = 0.3
        /// How much the horizontal delta must out-pull the vertical one before
        /// the gesture counts as a swipe rather than a scroll.
        private let axisDominanceFactor: CGFloat = 1.5
        /// Non-precise (mouse wheel) deltas arrive in coarse notches — scale
        /// them so one wheel flick feels like one trackpad flick.
        private let wheelScale: CGFloat = 8

        func apply(
            isEnabled: Bool,
            threshold: CGFloat,
            onSwipe: @escaping (HorizontalSwipeDirection) -> Void
        ) {
            self.isEnabled = isEnabled
            self.threshold = threshold
            self.onSwipe = onSwipe
            if !isEnabled { reset() }
        }

        func installMonitor(on view: NSView) {
            removeMonitor()
            self.view = view
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self] event in
                self?.handleScroll(event)
                return event
            }
        }

        func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            reset()
        }

        private func reset() {
            accumulated = 0
            didFire = false
            idleTask?.cancel()
            idleTask = nil
        }

        /// The monitor is window-wide; the gesture is not. Only a scroll whose
        /// pointer is actually over this view is ours — otherwise every scroll
        /// anywhere in the notch would page the tab underneath it.
        private func isOverView(_ event: NSEvent) -> Bool {
            guard let view, let window = view.window, event.window === window else { return false }
            return view.convert(view.bounds, to: nil).contains(event.locationInWindow)
        }

        private func handleScroll(_ event: NSEvent) {
            guard isEnabled, isOverView(event) else { return }

            if event.phase.contains(.ended) || event.phase.contains(.cancelled)
                || event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                reset()
                return
            }
            // A flick's momentum can carry far past the threshold on its own —
            // never let the tail page a second time.
            if didFire { return }

            let deltaX = event.scrollingDeltaX
            let deltaY = event.scrollingDeltaY
            guard abs(deltaX) >= axisDominanceFactor * abs(deltaY) else { return }

            let step = deltaX * (event.hasPreciseScrollingDeltas ? 1 : wheelScale)
            guard abs(step) > noiseThreshold else { return }

            // A reversal within one gesture restarts the count, so wobbling back
            // and forth can't add up to a page the user didn't ask for.
            accumulated = (accumulated.sign == step.sign) ? accumulated + step : step

            if abs(accumulated) >= threshold {
                didFire = true
                onSwipe(accumulated < 0 ? .left : .right)
                // Hold the fired state until the gesture actually ends (or goes
                // quiet), so the rest of the flick is swallowed.
                scheduleIdleReset()
                return
            }
            scheduleIdleReset()
        }

        private func scheduleIdleReset() {
            idleTask?.cancel()
            idleTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled else { return }
                self?.reset()
            }
        }
    }
}

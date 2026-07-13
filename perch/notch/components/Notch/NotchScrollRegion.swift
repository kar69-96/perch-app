//
//  NotchScrollRegion.swift
//  notch
//
//  Marks the regions of the open notch that own the scroll wheel themselves.
//

import SwiftUI

/// Marks a region whose own content scrolls (the calendar, the agent history
/// drawer, …).
///
/// The open notch reads raw wheel/trackpad swipes as notch gestures: swipe up
/// closes it, a long swipe down launches the Dashboard. Inside a scrollable
/// region that is wrong — the user is scrolling the *content*, and the notch
/// vanishing out from under them reads as a bug. While the cursor sits in any
/// region marked with this modifier, those notch gestures stand down.
///
/// It is a counter rather than a Bool so overlapping/nested regions can't leave
/// the flag stuck: each region only ever contributes its own +1/-1.
private struct NotchScrollRegionModifier: ViewModifier {
    @EnvironmentObject var vm: ViewModel

    /// This region's own contribution to the count — so a repeated hover event,
    /// or a disappear while hovered, can never double-count or under-count.
    @State private var isInside = false

    func body(content: Content) -> some View {
        content
            .onHover { setInside($0) }
            // The drawer can close (or the tab switch) while the cursor is still
            // inside it, and macOS then never sends the hover-exit — release the
            // claim here or notch gestures would stay disabled for good.
            .onDisappear { setInside(false) }
    }

    private func setInside(_ inside: Bool) {
        guard inside != isInside else { return }
        isInside = inside
        vm.hoveredScrollRegions = max(0, vm.hoveredScrollRegions + (inside ? 1 : -1))
    }
}

extension View {
    /// While the cursor is inside this view, scrolling belongs to the view — not
    /// to the notch's close / Dashboard swipe gestures.
    func notchScrollRegion() -> some View {
        modifier(NotchScrollRegionModifier())
    }
}

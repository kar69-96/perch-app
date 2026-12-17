//
//  PerchAgentScreenshotService.swift
//  notch
//
//  Serves the v5 agent's screenshot followups: base64 PNG of the active
//  window or the full (cursor) screen, using the Screen Recording grant
//  the app already holds. Mirrors CompanionScreenCaptureUtility's
//  mechanics; fails by THROWING — the caller answers the followup only on
//  success, and an unanswered screenshot followup times out honestly on
//  the agent side (by design; there is no error shape on that wire).
//

import AppKit
import ScreenCaptureKit

enum PerchAgentScreenshotError: LocalizedError {
    case screenRecordingPermissionNotLive
    case nothingToCapture
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .screenRecordingPermissionNotLive:
            return "screen recording permission is not live"
        case .nothingToCapture:
            return "no display or window available to capture"
        case .encodingFailed:
            return "could not encode the capture as PNG"
        }
    }
}

@MainActor
enum PerchAgentScreenshotService {
    /// Capture per the followup's target and return base64 PNG.
    static func captureBase64PNG(target: String, maxDimension: Int = 1400) async throws
        -> String
    {
        guard
            WindowPositionManager
                .shouldTreatScreenRecordingPermissionAsGrantedForSessionLaunch()
        else {
            throw PerchAgentScreenshotError.screenRecordingPermissionNotLive
        }
        let shareableContent = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true)

        let contentFilter: SCContentFilter
        let captureSize: CGSize
        if target == "full_screen" {
            (contentFilter, captureSize) = try fullScreenFilter(
                from: shareableContent)
        } else {
            // active_window, with a full-screen fallback when no window of
            // the frontmost app is capturable (e.g. it just quit).
            if let windowFilter = activeWindowFilter(from: shareableContent) {
                (contentFilter, captureSize) = windowFilter
            } else {
                (contentFilter, captureSize) = try fullScreenFilter(
                    from: shareableContent)
            }
        }

        let configuration = SCStreamConfiguration()
        let scale = min(
            1.0, CGFloat(maxDimension) / max(captureSize.width, captureSize.height))
        configuration.width = max(1, Int(captureSize.width * scale))
        configuration.height = max(1, Int(captureSize.height * scale))
        configuration.showsCursor = false

        let capturedImage = try await SCScreenshotManager.captureImage(
            contentFilter: contentFilter, configuration: configuration)
        guard
            let pngData = NSBitmapImageRep(cgImage: capturedImage)
                .representation(using: .png, properties: [:])
        else {
            throw PerchAgentScreenshotError.encodingFailed
        }
        return pngData.base64EncodedString()
    }

    private static func fullScreenFilter(from shareableContent: SCShareableContent)
        throws -> (SCContentFilter, CGSize)
    {
        let mouseLocation = NSEvent.mouseLocation
        let cursorDisplay =
            shareableContent.displays.first { display in
                NSScreen.screens.first {
                    $0.frame.contains(mouseLocation)
                        && $0.deviceDescription[
                            NSDeviceDescriptionKey("NSScreenNumber")]
                            as? CGDirectDisplayID == display.displayID
                } != nil
            } ?? shareableContent.displays.first
        guard let display = cursorDisplay else {
            throw PerchAgentScreenshotError.nothingToCapture
        }
        let ownBundleIdentifier = Bundle.main.bundleIdentifier
        let ownWindows = shareableContent.windows.filter {
            $0.owningApplication?.bundleIdentifier == ownBundleIdentifier
        }
        let filter = SCContentFilter(
            display: display, excludingWindows: ownWindows)
        return (filter, CGSize(width: display.width, height: display.height))
    }

    private static func activeWindowFilter(from shareableContent: SCShareableContent)
        -> (SCContentFilter, CGSize)?
    {
        guard
            let frontmostBundleIdentifier =
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        else { return nil }
        let frontmostWindows = shareableContent.windows.filter { window in
            window.owningApplication?.bundleIdentifier == frontmostBundleIdentifier
                && window.isOnScreen && window.frame.width > 40
                && window.frame.height > 40
        }
        // The frontmost app's largest on-screen window is the "active"
        // one for capture purposes (layer ordering is not exposed).
        guard
            let activeWindow = frontmostWindows.max(by: {
                $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
            })
        else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: activeWindow)
        return (filter, activeWindow.frame.size)
    }
}

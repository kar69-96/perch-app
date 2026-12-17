//
//  NotchTextInputController.swift
//  notch
//
//  Backing state for the notch text-input composer — the typed counterpart to
//  push-to-talk. The user opens it by pressing Control twice; it shows a text
//  field (with image attachments) inside a taller version of the listening bar,
//  wrapped in the same blue tracing-line glow as the voice agent.
//
//  This is a small shared store so three different owners can agree on one piece
//  of state without tight coupling:
//    • CompanionManager toggles it from the Control-double-tap shortcut.
//    • ContentView observes `isActive` to render the composer and the glow.
//    • The AppDelegate observes the posted notifications to grant/relinquish the
//      notch window's keyboard focus (see NotchSkyLightWindow.acceptsKeyInput).
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// One image the user attached to a typed message. The model receives these on the
/// vision path alongside (or instead of) the screen capture.
struct NotchTextInputAttachment: Identifiable, Equatable {
    let id = UUID()
    /// Display name shown under the thumbnail (e.g. the original file name).
    let fileName: String
    /// A small preview rendered in the composer's thumbnail row.
    let thumbnail: NSImage
    /// JPEG-encoded bytes handed to Claude's vision call. Pre-encoded once here so
    /// the send path never has to touch image conversion.
    let jpegData: Data

    static func == (lhs: NotchTextInputAttachment, rhs: NotchTextInputAttachment) -> Bool {
        lhs.id == rhs.id
    }
}

/// One file or FOLDER the user handed to Perch with a message — the thing they mean by
/// "these" in "convert these to excel".
///
/// This is deliberately NOT an image attachment. An image rides the vision path as pixels,
/// which is useless for a folder of CSVs: what an agent needs there is the PATH, so it can
/// actually open the files. Before this existed, dropping a folder on the notch loaded it as
/// an `NSImage`, got `nil`, and silently dropped it on the floor — the user watched their
/// folder disappear into a request the agent could not answer.
struct NotchFileAttachment: Identifiable, Equatable {
    let id = UUID()
    /// Display name shown in the composer's attachment row.
    let fileName: String
    /// The absolute path on disk. This is the payload — it goes to the sidecar, which passes
    /// it to the build tool as a readable input.
    let path: String
    /// Folders get a different icon and read differently in the prompt ("a folder of files").
    let isDirectory: Bool

    static func == (lhs: NotchFileAttachment, rhs: NotchFileAttachment) -> Bool {
        lhs.id == rhs.id
    }
}

@MainActor
final class NotchTextInputController: ObservableObject {
    static let shared = NotchTextInputController()

    /// True while the composer is on screen. Drives the notch surface + glow.
    @Published private(set) var isActive: Bool = false

    /// The in-progress message text, bound to the composer's text field.
    @Published var draftText: String = ""

    /// Image attachments staged for the next send, in the order they were added.
    @Published private(set) var attachments: [NotchTextInputAttachment] = []

    /// File/folder attachments staged for the next send. These carry PATHS (not pixels) and
    /// are what an agent task actually operates on — e.g. the folder of CSVs the user dropped.
    @Published private(set) var fileAttachments: [NotchFileAttachment] = []

    /// The composer's current rendered content height, reported by the composer view
    /// as its bubbles/attachments/input grow. The AppDelegate resizes the notch
    /// window to match so the notch grows to fit the chat thread. 0 when closed.
    @Published var measuredComposerContentHeight: CGFloat = 0

    /// Cap so a runaway paste/drop can't stage an unbounded number of images.
    private let maximumAttachmentCount = 6

    /// Set when the composer opened the tray via its "+" button so it can be
    /// restored (with its staged context intact) once the tray closes.
    private(set) var shouldRestoreComposerAfterTray = false

    private init() {}

    /// True when there is something worth sending (text, an image, or a file/folder).
    var canSend: Bool {
        !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !attachments.isEmpty
            || !fileAttachments.isEmpty
    }

    // MARK: - Activation

    /// Control-double-tap behavior: open the composer if closed, dismiss if open.
    func toggle() {
        isActive ? dismiss() : activate()
    }

    func activate() {
        guard !isActive else { return }
        isActive = true
        // Ask the AppDelegate to let the notch window become key so the field can
        // receive keystrokes (the window refuses key status otherwise).
        NotificationCenter.default.post(name: .perchShowTextInput, object: nil)
    }

    /// Clear the draft + attachments after a send WITHOUT closing the composer, so
    /// the persistent chat thread stays open for follow-ups. Deliberately does not
    /// flip `isActive` or post `.perchTextInputDidDismiss`, so the notch window keeps
    /// its keyboard focus (`acceptsKeyInput`) between messages.
    func clearDraftAfterSend() {
        draftText = ""
        attachments = []
        fileAttachments = []
    }

    /// Close the composer and clear the draft. Safe to call when already closed.
    func dismiss() {
        guard isActive else { return }
        isActive = false
        draftText = ""
        attachments = []
        fileAttachments = []
        measuredComposerContentHeight = 0
        NotificationCenter.default.post(name: .perchTextInputDidDismiss, object: nil)
    }

    // MARK: - Tray (context drop zone)

    /// Open the notch's tray page to stage image context for the next query. If the
    /// composer is currently up, hide it WITHOUT clearing its draft or attachments
    /// (so the staged context survives) and remember to restore it once the tray
    /// closes. Called by the composer's "+" button.
    func requestTray() {
        if isActive {
            shouldRestoreComposerAfterTray = true
            isActive = false
            // Relinquish keyboard focus + restore normal window sizing while the tray
            // is shown, without wiping the draft/attachments the way `dismiss()` does.
            NotificationCenter.default.post(name: .perchTextInputDidDismiss, object: nil)
        }
        NotificationCenter.default.post(name: .perchShowShelf, object: nil)
    }

    /// Arm the composer to open once the tray closes — used after a tray drop so
    /// the user lands in the text box with the dropped image(s) already attached,
    /// regardless of how the tray was opened (drag-into-notch or the "+" button).
    func showComposerAfterTrayCloses() {
        shouldRestoreComposerAfterTray = true
    }

    /// Bring the composer back after the tray closes, with its draft + staged
    /// context intact. No-op unless the composer opened the tray itself.
    func restoreComposerAfterTray() {
        guard shouldRestoreComposerAfterTray else { return }
        shouldRestoreComposerAfterTray = false
        activate()
    }

    // MARK: - Attachments

    /// Stage whatever the user dropped or pasted.
    ///
    /// Ordering matters, and it is the fix for a real bug: raw image DATA (a pasted
    /// screenshot) becomes an image attachment, but a file URL is now resolved by what it
    /// actually IS — an image file still rides the vision path, while anything else (a
    /// folder, a .csv, a .zip) is kept as a FILE attachment carrying its path. Previously
    /// every file URL was force-decoded as an `NSImage`, so a dropped folder silently
    /// vanished and the user's "convert these" referred to nothing.
    ///
    /// Shared by the composer's drop/paste handlers and the tray's drop handler, so both
    /// paths behave identically. Loading is async per provider.
    func ingest(providers: [NSItemProvider]) {
        for provider in providers {
            // A file URL is checked FIRST: an image on disk carries both representations, and
            // we want the path-aware branch to decide which one it is, rather than letting
            // `canLoadObject(NSImage)` swallow every file.
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { fileURL, _ in
                    guard let fileURL else { return }
                    Task { @MainActor in
                        self.addAttachment(fromFileURL: fileURL)
                    }
                }
            } else if provider.canLoadObject(ofClass: NSImage.self) {
                _ = provider.loadObject(ofClass: NSImage.self) { object, _ in
                    guard let image = object as? NSImage else { return }
                    Task { @MainActor in
                        self.addImageAttachment(image, fileName: "Pasted image")
                    }
                }
            }
        }
    }

    func removeAttachment(id: UUID) {
        attachments.removeAll { $0.id == id }
        fileAttachments.removeAll { $0.id == id }
    }

    /// Stage anything from disk: an image becomes a vision attachment, everything else — a
    /// folder, a spreadsheet, an archive — becomes a file attachment carrying its path.
    ///
    /// A FOLDER is never treated as an image even if it somehow decodes, because the agent's
    /// job is to open what's inside it.
    func addAttachment(fromFileURL fileURL: URL) {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: fileURL.path, isDirectory: &isDirectory
        )
        guard exists else { return }

        if !isDirectory.boolValue, let image = NSImage(contentsOf: fileURL) {
            addImageAttachment(image, fileName: fileURL.lastPathComponent)
            return
        }
        addFileAttachment(fileURL, isDirectory: isDirectory.boolValue)
    }

    /// Stage a file/folder path for the next send.
    func addFileAttachment(_ fileURL: URL, isDirectory: Bool) {
        guard fileAttachments.count < maximumAttachmentCount else { return }
        let standardizedPath = fileURL.standardizedFileURL.path
        // Dropping the same folder twice should stage it once, not twice.
        guard !fileAttachments.contains(where: { $0.path == standardizedPath }) else { return }
        fileAttachments.append(
            NotchFileAttachment(
                fileName: fileURL.lastPathComponent,
                path: standardizedPath,
                isDirectory: isDirectory
            )
        )
    }

    /// Stage an image from a file on disk (used by the "+" picker).
    /// Silently ignores anything that isn't a decodable image.
    func addImageAttachment(fromFileURL fileURL: URL) {
        guard let image = NSImage(contentsOf: fileURL) else { return }
        addImageAttachment(image, fileName: fileURL.lastPathComponent)
    }

    /// Stage an image already in memory (used by paste and image drops).
    func addImageAttachment(_ image: NSImage, fileName: String) {
        guard attachments.count < maximumAttachmentCount else { return }
        guard let jpegData = Self.jpegData(from: image) else { return }
        let thumbnail = Self.thumbnail(from: image)
        attachments.append(
            NotchTextInputAttachment(fileName: fileName, thumbnail: thumbnail, jpegData: jpegData)
        )
    }

    // MARK: - Image encoding helpers

    /// Encode an NSImage to JPEG bytes for the vision call. Returns nil if the
    /// image has no usable bitmap representation.
    private static func jpegData(from image: NSImage) -> Data? {
        guard let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData) else { return nil }
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }

    /// Downscale to a small square-ish preview so the thumbnail row stays light.
    private static func thumbnail(from image: NSImage) -> NSImage {
        let maximumThumbnailEdge: CGFloat = 96
        let originalSize = image.size
        guard originalSize.width > 0, originalSize.height > 0 else { return image }

        let scale = min(
            maximumThumbnailEdge / originalSize.width,
            maximumThumbnailEdge / originalSize.height,
            1.0
        )
        let targetSize = NSSize(
            width: originalSize.width * scale,
            height: originalSize.height * scale
        )

        let thumbnail = NSImage(size: targetSize)
        thumbnail.lockFocus()
        image.draw(
            in: NSRect(origin: .zero, size: targetSize),
            from: NSRect(origin: .zero, size: originalSize),
            operation: .copy,
            fraction: 1.0
        )
        thumbnail.unlockFocus()
        return thumbnail
    }
}

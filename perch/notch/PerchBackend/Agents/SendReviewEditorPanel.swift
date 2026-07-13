//
//  SendReviewEditorPanel.swift
//  Perch
//
//  The expanded state of the final send-review gate: a floating, glassy
//  black-tinted window holding the exact message a run is about to send, pared
//  down to the bare items needed to proofread or edit — the envelope lines
//  (FROM as the connected account's real address, TO, SUBJECT), the body as
//  plain text on the surface (no boxed chrome), a quiet attachments line, and
//  the two verdicts. "Send" approves the edited draft (the sidecar writes the
//  edits back into the outbound call before it executes); "Don't send" declines
//  and the task is abandoned.
//
//  AppKit is used only for the window shell (NSPanel is the supported way to
//  float a borderless, key-accepting utility window) and the behind-window
//  blur (NSVisualEffectView); everything inside is SwiftUI. The panel observes
//  the run and closes itself if the review resolves elsewhere (answered on the
//  stage card, run cancelled, sidecar died).
//

import AppKit
import Combine
import SwiftUI

// MARK: - Window controller

/// Presents (and owns) the single floating review-editor panel. One at a time:
/// presenting a new review closes any editor already open.
@MainActor
final class SendReviewEditorWindowController {

    static let shared = SendReviewEditorWindowController()

    private var panel: NSPanel?
    /// Watches the presented run's pending review so the panel never outlives the
    /// gate it edits (answered from the stage card, cancelled, or timed out).
    private var reviewLifetimeCancellable: AnyCancellable?

    func present(run: BrowserSubagentRun, subagentManager: BrowserSubagentManager) {
        guard let sendReview = run.pendingSendReview else { return }
        close()

        let editorView = SendReviewEditorView(
            sendReview: sendReview,
            identityColor: AgentGradientOrb.identityColor(for: run.gradientSeed),
            onRespond: { [weak self] approved, editedDraft in
                Task { @MainActor in
                    await subagentManager.respondToSendReview(
                        subagentId: run.id, approved: approved, editedDraft: editedDraft
                    )
                    self?.close()
                }
            },
            onClose: { [weak self] in self?.close() }
        )

        let hostingView = NSHostingView(rootView: editorView)
        let newPanel = SendReviewKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 460),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.contentView = hostingView
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true
        newPanel.level = .floating
        newPanel.isMovableByWindowBackground = true
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newPanel.isReleasedWhenClosed = false
        newPanel.center()
        newPanel.makeKeyAndOrderFront(nil)
        panel = newPanel

        // The gate can resolve without this window (stage-card answer, cancel,
        // sidecar death) — close in lockstep so the user never edits a message
        // whose send was already decided.
        reviewLifetimeCancellable = run.$pendingSendReview
            .receive(on: DispatchQueue.main)
            .sink { [weak self] currentReview in
                if currentReview?.id != sendReview.id {
                    self?.close()
                }
            }
    }

    func close() {
        reviewLifetimeCancellable = nil
        panel?.orderOut(nil)
        panel = nil
    }
}

/// A borderless panel that can still take keyboard focus — required for the
/// editor's text fields, since borderless windows refuse key status by default.
private final class SendReviewKeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// The behind-window blur that makes the panel read as slightly-opaque black
/// glass: whatever is behind the window shows through, dimmed by the tint the
/// SwiftUI layer draws over it.
private struct BehindWindowBlurView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let effectView = NSVisualEffectView()
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        return effectView
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - Editor view

struct SendReviewEditorView: View {
    let sendReview: PendingBrowserSubagentSendReview
    /// The asking agent's identity color — ties the window back to its agent.
    let identityColor: Color
    /// (approved, editedDraft) — editedDraft carries only the fields the review
    /// declared editable, or nil when nothing may be written back.
    let onRespond: (_ approved: Bool, _ editedDraft: [String: Any]?) -> Void
    let onClose: () -> Void

    @State private var toText: String
    @State private var ccText: String
    @State private var subjectText: String
    @State private var bodyText: String
    @State private var attachments: [BrowserSubagentSendReviewAttachment]

    init(
        sendReview: PendingBrowserSubagentSendReview,
        identityColor: Color,
        onRespond: @escaping (_ approved: Bool, _ editedDraft: [String: Any]?) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.sendReview = sendReview
        self.identityColor = identityColor
        self.onRespond = onRespond
        self.onClose = onClose
        _toText = State(initialValue: sendReview.to.joined(separator: ", "))
        _ccText = State(initialValue: sendReview.cc.joined(separator: ", "))
        _subjectText = State(initialValue: sendReview.subject ?? "")
        _bodyText = State(initialValue: sendReview.body)
        _attachments = State(initialValue: sendReview.attachments)
    }

    private func isEditable(_ fieldName: String) -> Bool {
        sendReview.editableFields.contains(fieldName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            envelopeLines
            bodyEditor
                .padding(.top, 14)
            footer
                .padding(.top, 12)
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 14)
        .frame(width: 500)
        .background(
            // Slightly-opaque smoky glass (the terminal-like look the user picked):
            // behind-window blur under a translucent slate tint, so the desktop
            // shows through faintly and the text sits directly on the tint.
            ZStack {
                BehindWindowBlurView()
                Color(red: 0.10, green: 0.105, blue: 0.135).opacity(0.72)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
        // A quiet way out that decides nothing — the agent keeps waiting.
        .overlay(alignment: .topTrailing) {
            closeButton
                .padding(10)
        }
    }

    // MARK: Envelope (bare lines: FROM / TO / [CC] / SUBJECT)

    private var envelopeLines: some View {
        VStack(spacing: 0) {
            // FROM is display-only: the message leaves through the account the
            // user connected — shown as that account's real address when the
            // sidecar could read it.
            envelopeLine(label: "FROM") {
                Text(sendReview.fromAddress
                    ?? "Your connected \(sendReview.appSlug.capitalized) account")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(white: 0.55))
            }
            // A public post (a tweet, a repo comment) has no recipient at all —
            // the TO line disappears rather than showing an empty dash, so the
            // one editor ports to any written task without app-specific views.
            if !sendReview.to.isEmpty || isEditable("to") {
                envelopeLine(label: "TO") {
                    editableField("Recipient", text: $toText, fieldName: "to")
                }
            }
            // Every remaining line is presence-driven, never app-driven: a row
            // exists exactly when the draft carries that field (or the sidecar can
            // write it back) — so the one editor ports to any written task.
            if !sendReview.cc.isEmpty {
                envelopeLine(label: "CC") {
                    editableField("Cc", text: $ccText, fieldName: "cc")
                }
            }
            if sendReview.subject != nil || isEditable("subject") {
                envelopeLine(label: "SUBJECT") {
                    editableField("Subject", text: $subjectText, fieldName: "subject")
                }
            }
        }
    }

    private func envelopeLine(label: String, @ViewBuilder content: () -> some View) -> some View {
        // No rules, no boxes — dim label + text straight on the tint, per the
        // picked terminal-like look.
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .kerning(0.8)
                .foregroundStyle(Color.white.opacity(0.38))
                .frame(width: 50, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
    }

    /// An envelope field that is a live text field when the sidecar can write the
    /// edit back, and plain text when it can't (never offer an edit that would be
    /// silently dropped).
    @ViewBuilder
    private func editableField(
        _ placeholder: String, text: Binding<String>, fieldName: String
    ) -> some View {
        if isEditable(fieldName) {
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
        } else {
            Text(text.wrappedValue.isEmpty ? "—" : text.wrappedValue)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(white: 0.75))
        }
    }

    // MARK: Body — plain text on the glass, no boxed chrome

    @ViewBuilder
    private var bodyEditor: some View {
        if isEditable("body") {
            TextEditor(text: $bodyText)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(Color(white: 0.93))
                .lineSpacing(4)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 170, maxHeight: 240)
        } else {
            ScrollView {
                Text(bodyText)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Color(white: 0.85))
                    .lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 170, maxHeight: 240)
        }
    }

    // MARK: Footer — attachments left, verdicts right, one hairline above

    private var footer: some View {
        HStack(spacing: 8) {
            attachmentsCluster
            Spacer(minLength: 8)
            Button {
                onRespond(false, nil)
            } label: {
                Text("Don't send")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .sendReviewPointingHandCursor()
            Button {
                onRespond(true, editedDraftDictionary())
            } label: {
                Text("Send")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 7)
                    // Green = go, matching the notch card's check verdict; amber
                    // stays the "needs you" status color, not the action color.
                    .background(Capsule().fill(DS.Colors.success))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .sendReviewPointingHandCursor()
        }
        .padding(.top, 10)
    }

    /// The attachments as one quiet inline line: each name with its remove ✕,
    /// then "+ Add" when the sidecar can write attachments back.
    private var attachmentsCluster: some View {
        HStack(spacing: 9) {
            ForEach(attachments) { attachment in
                HStack(spacing: 4) {
                    Image(systemName: "paperclip")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(Color(white: 0.55))
                    Text(attachment.name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(white: 0.72))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 130)
                        .help(attachment.path ?? attachment.name)
                    if isEditable("attachments") {
                        Button {
                            attachments.removeAll { $0.id == attachment.id }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 7, weight: .bold))
                                .foregroundStyle(Color(white: 0.5))
                                .contentShape(Rectangle().inset(by: -4))
                        }
                        .buttonStyle(.plain)
                        .sendReviewPointingHandCursor()
                        .help("Remove this attachment")
                    }
                }
            }
            if isEditable("attachments") {
                Button(action: addAttachments) {
                    Text("+ Add")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(white: 0.62))
                        .contentShape(Rectangle().inset(by: -4))
                }
                .buttonStyle(.plain)
                .sendReviewPointingHandCursor()
                .help("Attach a file")
            }
        }
    }

    private func addAttachments() {
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = true
        openPanel.message = "Choose files to attach"
        guard openPanel.runModal() == .OK else { return }
        let addedAttachments = openPanel.urls.map { fileUrl in
            BrowserSubagentSendReviewAttachment(
                name: fileUrl.lastPathComponent, path: fileUrl.path
            )
        }
        // Immutable-style append: new array, de-duped by path.
        let existingIds = Set(attachments.map(\.id))
        attachments = attachments + addedAttachments.filter { !existingIds.contains($0.id) }
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(Color(white: 0.55))
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.white.opacity(0.07)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .sendReviewPointingHandCursor()
        .help("Close without deciding — the agent keeps waiting")
    }

    // MARK: Edited draft

    /// Splits a comma/newline-separated recipients field into clean entries.
    private func parseRecipients(_ rawText: String) -> [String] {
        rawText
            .split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// The draft dictionary sent back on approval — ONLY fields the review
    /// declared editable, so the sidecar never receives an edit it can't apply.
    private func editedDraftDictionary() -> [String: Any]? {
        var editedDraft: [String: Any] = [:]
        if isEditable("to") { editedDraft["to"] = parseRecipients(toText) }
        if isEditable("cc") { editedDraft["cc"] = parseRecipients(ccText) }
        if isEditable("subject") { editedDraft["subject"] = subjectText }
        if isEditable("body") { editedDraft["body"] = bodyText }
        if isEditable("attachments") {
            editedDraft["attachments"] = attachments.map { attachment -> [String: Any] in
                var entry: [String: Any] = ["name": attachment.name]
                if let path = attachment.path { entry["path"] = path }
                return entry
            }
        }
        return editedDraft.isEmpty ? nil : editedDraft
    }
}

// MARK: - Cursor helper

extension View {
    /// Pointer feedback for the review editor's buttons (named distinctly — the
    /// Agents tab and composer keep their own fileprivate equivalents).
    fileprivate func sendReviewPointingHandCursor() -> some View {
        onHover { isHovering in
            if isHovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
    }
}

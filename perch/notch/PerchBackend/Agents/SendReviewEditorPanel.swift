//
//  SendReviewEditorPanel.swift
//  Perch
//
//  The expanded state of the final send-review gate: a lightweight floating
//  editor window for the exact message a run is about to send. Shows the full
//  envelope — From (the connected account), To, Cc/Bcc, Subject — the editable
//  body, and the attachments (add / remove). "Send" approves the edited draft
//  (the sidecar writes the edits back into the outbound call before it
//  executes); "Don't send" declines and the task is abandoned.
//
//  AppKit is used only for the window shell (NSPanel is the supported way to
//  float a borderless, key-accepting utility window); everything inside is
//  SwiftUI. The panel observes the run and closes itself if the review resolves
//  elsewhere (answered on the stage card, run cancelled, sidecar died).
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
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 480),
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
    @State private var bccText: String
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
        _bccText = State(initialValue: sendReview.bcc.joined(separator: ", "))
        _subjectText = State(initialValue: sendReview.subject ?? "")
        _bodyText = State(initialValue: sendReview.body)
        _attachments = State(initialValue: sendReview.attachments)
    }

    private var isEmail: Bool { sendReview.channel == "email" }

    private func isEditable(_ fieldName: String) -> Bool {
        sendReview.editableFields.contains(fieldName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            titleBar
            Divider().overlay(Color.white.opacity(0.08))
            envelopeFields
                .padding(.horizontal, 18)
                .padding(.top, 12)
            bodyEditor
                .padding(.horizontal, 18)
                .padding(.top, 10)
            attachmentsRow
                .padding(.horizontal, 18)
                .padding(.top, 10)
            footer
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
        }
        .frame(width: 560)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(hex: "121316"))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
    }

    // MARK: Title bar

    private var titleBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(identityColor)
                .frame(width: 8, height: 8)
                .shadow(color: identityColor.opacity(0.7), radius: 4)
            Text("Review before sending")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
            Text("via \(sendReview.appSlug.capitalized)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color(white: 0.55))
                .help(sendReview.actionSlug)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color(white: 0.6))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.white.opacity(0.07)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .sendReviewPointingHandCursor()
            .help("Close without deciding — the agent keeps waiting")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: Envelope (From / To / Cc / Bcc / Subject)

    private var envelopeFields: some View {
        VStack(spacing: 7) {
            // From is display-only: the message leaves through the account the
            // user connected — there is nothing else it could send as.
            envelopeRow(label: "FROM") {
                Text("Your connected \(sendReview.appSlug.capitalized) account")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(white: 0.55))
            }
            envelopeRow(label: "TO") {
                editableField("Recipient", text: $toText, fieldName: "to")
            }
            if isEmail {
                envelopeRow(label: "CC") {
                    editableField("Add cc…", text: $ccText, fieldName: "cc")
                }
                envelopeRow(label: "BCC") {
                    editableField("Add bcc…", text: $bccText, fieldName: "bcc")
                }
                envelopeRow(label: "SUBJECT") {
                    editableField("Subject", text: $subjectText, fieldName: "subject")
                }
            }
        }
    }

    private func envelopeRow(label: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .kerning(0.8)
                .foregroundStyle(Color(white: 0.45))
                .frame(width: 52, alignment: .trailing)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1)
        }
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
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
        } else {
            Text(text.wrappedValue.isEmpty ? "—" : text.wrappedValue)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(white: 0.75))
        }
    }

    // MARK: Body

    @ViewBuilder
    private var bodyEditor: some View {
        if isEditable("body") {
            TextEditor(text: $bodyText)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(.white)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 150, maxHeight: 220)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.04))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                )
        } else {
            ScrollView {
                Text(bodyText)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(Color(white: 0.8))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(minHeight: 150, maxHeight: 220)
        }
    }

    // MARK: Attachments

    private var attachmentsRow: some View {
        HStack(spacing: 6) {
            ForEach(attachments) { attachment in
                attachmentChip(attachment)
            }
            if isEditable("attachments") {
                Button(action: addAttachments) {
                    HStack(spacing: 4) {
                        Image(systemName: "paperclip")
                            .font(.system(size: 9, weight: .semibold))
                        Text(attachments.isEmpty ? "Add attachment" : "Add")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(Color(white: 0.75))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        Capsule().strokeBorder(
                            Color.white.opacity(0.18),
                            style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                        )
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .sendReviewPointingHandCursor()
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 26)
    }

    private func attachmentChip(_ attachment: BrowserSubagentSendReviewAttachment) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "paperclip")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(Color(white: 0.6))
            Text(attachment.name)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color(white: 0.85))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(attachment.path ?? attachment.name)
            if isEditable("attachments") {
                Button {
                    attachments.removeAll { $0.id == attachment.id }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(Color(white: 0.55))
                        .contentShape(Rectangle().inset(by: -4))
                }
                .buttonStyle(.plain)
                .sendReviewPointingHandCursor()
                .help("Remove this attachment")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.white.opacity(0.07)))
        .frame(maxWidth: 180)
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

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Text(sendReview.channel == "email" ? "Nothing sends until you approve." : "Nothing posts until you approve.")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color(white: 0.45))
            Spacer()
            Button {
                onRespond(false, nil)
            } label: {
                Text("Don't send")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .sendReviewPointingHandCursor()
            Button {
                onRespond(true, editedDraftDictionary())
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 10, weight: .bold))
                    Text("Send")
                        .font(.system(size: 12, weight: .bold))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 18)
                .padding(.vertical, 7)
                .background(Capsule().fill(DS.Colors.warning))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .sendReviewPointingHandCursor()
        }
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
        if isEditable("bcc") { editedDraft["bcc"] = parseRecipients(bccText) }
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

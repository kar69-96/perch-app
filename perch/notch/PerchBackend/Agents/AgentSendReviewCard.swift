//
//  AgentSendReviewCard.swift
//  Perch
//
//  The compact in-notch preview for the FINAL send-review gate: a run is about
//  to deliver a message to an external person (email / chat) and is blocked
//  until the user answers. Renders in the middle band of that agent's live
//  stage — the same takeover the `connect_app` card does — as the picked
//  "hero quote" design: a one-line "Send to <recipient>" caption with the Edit
//  pencil right beside it, and the message itself as a word-capped quote with
//  an amber rule. Deliberately super simple: reading + the Send / Don't send
//  verdicts (stage actions column) happen right here; the pencil opens the
//  lightweight review editor window (SendReviewEditorPanel) for the full
//  To / From / Subject / body / attachment editing.
//

import AppKit
import SwiftUI

struct AgentSendReviewCardView: View {
    let sendReview: PendingBrowserSubagentSendReview
    /// The asking agent's identity color — the card is that agent's chrome.
    let identityColor: Color
    /// Opens the review editor window with the full editable draft.
    let onExpand: () -> Void

    /// How many words of the message the condensed preview shows before "…" —
    /// enough to know what's being said, small enough to stay non-intrusive.
    private static let previewWordLimit = 22

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            captionRow
            quotedPreview
        }
        .frame(maxWidth: 340, alignment: .leading)
    }

    /// "Send to <recipient>" + the Edit pencil, in one scannable line. The
    /// pencil sits here — next to the destination, before the eye reaches the
    /// message — so editing is one reach away from the thing being judged.
    private var captionRow: some View {
        HStack(spacing: 6) {
            Image(systemName: channelGlyphName)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(DS.Colors.warning)
            // "Send to Mom" / "Send to #design-team", but a recipient-less draft
            // (a tweet, a public comment) reads "Post on X" — destinationDisplay
            // already falls back to the app's name when there's no recipient.
            Text(sendReview.to.isEmpty ? "Post on" : "Send to")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color(white: 0.66))
                .lineLimit(1)
            Text(sendReview.destinationDisplay)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
            editPencilButton
        }
    }

    /// The message itself, word-capped, as a quote on an amber rule — the
    /// payload is the card's subject, not chrome around it.
    private var quotedPreview: some View {
        HStack(alignment: .top, spacing: 0) {
            Rectangle()
                .fill(DS.Colors.warning)
                .frame(width: 2)
            Text("\u{201C}\(wordCappedBody)\u{201D}")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color(white: 0.91))
                .lineLimit(3)
                .lineSpacing(3)
                .multilineTextAlignment(.leading)
                .padding(.leading, 12)
        }
        .padding(.vertical, 2)
    }

    /// The Edit affordance: a small pencil in the gate's amber accent, so the
    /// one editable thing on the card reads as part of the "needs you" moment.
    private var editPencilButton: some View {
        Button(action: onExpand) {
            Image(systemName: "pencil")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(DS.Colors.warning)
                .frame(width: 20, height: 20)
                .background(Circle().fill(DS.Colors.warning.opacity(0.16)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            if isHovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
        .help("Edit the message before it sends")
    }

    /// The first `previewWordLimit` words of the body (newlines flattened so the
    /// quote stays a compact block), with an ellipsis when anything was cut.
    private var wordCappedBody: String {
        let words = sendReview.body
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .map(String.init)
        if words.count <= Self.previewWordLimit {
            return words.joined(separator: " ")
        }
        return words.prefix(Self.previewWordLimit).joined(separator: " ") + "…"
    }

    private var channelGlyphName: String {
        switch sendReview.channel {
        case "email": return "envelope.fill"
        case "chat": return "bubble.left.fill"
        default: return "paperplane.fill"
        }
    }
}

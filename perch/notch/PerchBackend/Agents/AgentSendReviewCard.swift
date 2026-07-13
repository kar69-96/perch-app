//
//  AgentSendReviewCard.swift
//  Perch
//
//  The compact in-notch notification for the FINAL send-review gate: a run is
//  about to deliver a message to an external person (email / chat / post) and
//  is blocked until the user answers. Renders in the middle band of that
//  agent's live stage — the same takeover the `connect_app` card does — as one
//  self-contained notification box: a "Send to <recipient>" caption with a blue
//  Edit pencil, the message as a word-capped quote on an amber rule that grows
//  and shrinks with its length, and the two verdicts (green ✓ = send, ✕ =
//  don't) snug against the message. The box sits on a lighter rounded surface
//  so it reads as a notification above the stage, vertically centered.
//

import AppKit
import SwiftUI

struct AgentSendReviewCardView: View {
    let sendReview: PendingBrowserSubagentSendReview
    /// The asking agent's identity color — the card is that agent's chrome.
    let identityColor: Color
    /// Opens the review editor window with the full editable draft.
    let onExpand: () -> Void
    /// The user's verdict: true sends the draft exactly as previewed, false
    /// declines the send (the task is abandoned).
    let onRespond: (Bool) -> Void

    /// How many words of the message the condensed preview shows before "…" —
    /// enough to know what's being said, small enough to stay non-intrusive.
    private static let previewWordLimit = 32

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 7) {
                captionRow
                quotedPreview
            }
            verdictStack
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        // The notification surface: a lighter rounded box above the stage's
        // black, so the ask reads as a distinct thing that arrived — not as
        // more stage chrome.
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.09), lineWidth: 1)
        )
    }

    /// "Send to <recipient>" ("Post on <App>" for recipient-less public posts)
    /// + the Edit pencil, in one scannable line. The pencil sits here — next to
    /// the destination, before the eye reaches the message — so editing is one
    /// reach away from the thing being judged.
    private var captionRow: some View {
        HStack(spacing: 6) {
            Image(systemName: channelGlyphName)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(DS.Colors.warning)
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

    /// The message itself, word-capped, as a quote on an amber rule. No fixed
    /// height: a one-liner renders one line, a longer draft grows to four, and
    /// the stage keeps the whole notification vertically centered either way.
    private var quotedPreview: some View {
        Text("\u{201C}\(wordCappedBody)\u{201D}")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Color(white: 0.91))
            .lineLimit(4)
            .lineSpacing(3)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 296, alignment: .leading)
            .padding(.leading, 12)
            // The amber rule is an OVERLAY sized to the text, never a sibling —
            // a sibling Rectangle greedily accepts the stage's full height and
            // stretches a one-line quote into a tall empty block.
            .overlay(alignment: .leading) {
                // Blue, matching the Edit pencil: the quote is the editable
                // content; amber stays the run-status color (glow, waiting).
                Capsule().fill(DS.Colors.info).frame(width: 2)
            }
            .padding(.vertical, 2)
    }

    /// The two verdicts, snug beside the message: green check sends, ✕ refuses.
    private var verdictStack: some View {
        VStack(spacing: 8) {
            SendReviewVerdictCircleButton(
                systemImageName: "checkmark",
                glyphColor: Color(red: 0.02, green: 0.07, blue: 0.04),
                fill: DS.Colors.success,
                action: { onRespond(true) }
            )
            .help("Send it")
            SendReviewVerdictCircleButton(
                systemImageName: "xmark",
                glyphColor: Color(white: 0.91),
                fill: Color.white.opacity(0.12),
                action: { onRespond(false) }
            )
            .help("Don't send")
        }
    }

    /// The Edit affordance: a small blue pencil that opens the full review
    /// editor — blue marks "act on this", distinct from the amber status.
    private var editPencilButton: some View {
        Button(action: onExpand) {
            Image(systemName: "pencil")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(DS.Colors.info)
                .frame(width: 20, height: 20)
                .background(Circle().fill(DS.Colors.info.opacity(0.16)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .sendReviewCardPointingHandCursor()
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

/// A bare circular icon verdict (✓ / ✕) — the send gate's two answers need no
/// words.
private struct SendReviewVerdictCircleButton: View {
    let systemImageName: String
    let glyphColor: Color
    let fill: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImageName)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(glyphColor)
                .frame(width: 30, height: 30)
                .background(Circle().fill(fill))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .sendReviewCardPointingHandCursor()
    }
}

extension View {
    /// Pointer feedback for the card's buttons (named distinctly — other files
    /// keep their own fileprivate equivalents).
    fileprivate func sendReviewCardPointingHandCursor() -> some View {
        onHover { isHovering in
            if isHovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
    }
}

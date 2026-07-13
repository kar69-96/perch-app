//
//  AgentSendReviewCard.swift
//  Perch
//
//  The compact in-notch preview for the FINAL send-review gate: a run is about
//  to deliver a message to an external person (email / chat) and is blocked
//  until the user answers. Renders in the middle band of that agent's live
//  stage — the same takeover the `connect_app` card does — showing who the
//  message goes to and the first lines of what it says. Deliberately
//  non-intrusive: reading + Send / Don't send happens right here; the expand
//  button opens the lightweight review editor window (SendReviewEditorPanel)
//  for full To / From / Subject / body / attachment editing.
//

import AppKit
import SwiftUI

struct AgentSendReviewCardView: View {
    let sendReview: PendingBrowserSubagentSendReview
    /// The asking agent's identity color — the card is that agent's chrome.
    let identityColor: Color
    /// Opens the review editor window with the full editable draft.
    let onExpand: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            headerRow
            destinationRow
            bodyPreview
        }
        .frame(maxWidth: 300, alignment: .leading)
    }

    /// "Review before sending" + the channel glyph, in the amber "needs you"
    /// language — status is amber, identity stays on the orb.
    private var headerRow: some View {
        HStack(spacing: 6) {
            Image(systemName: channelGlyphName)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(DS.Colors.warning)
            Text("Review before sending")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Spacer(minLength: 6)
            expandButton
        }
    }

    /// Who the message goes to (and its subject, for email) in one scannable line.
    private var destinationRow: some View {
        HStack(spacing: 5) {
            Text("TO")
                .font(.system(size: 8.5, weight: .bold))
                .kerning(0.8)
                .foregroundStyle(Color(white: 0.5))
            Text(sendReview.destinationDisplay)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color(white: 0.92))
                .lineLimit(1)
                .truncationMode(.middle)
            if let subject = sendReview.subject, !subject.isEmpty {
                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(white: 0.4))
                Text(subject)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(white: 0.75))
                    .lineLimit(1)
            }
        }
    }

    /// The first lines of the message itself — the thing being approved — plus
    /// an attachment count when the draft carries any.
    private var bodyPreview: some View {
        HStack(alignment: .top, spacing: 6) {
            Text(sendReview.body)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(Color(white: 0.62))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            if !sendReview.attachments.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "paperclip")
                        .font(.system(size: 8, weight: .semibold))
                    Text("\(sendReview.attachments.count)")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(Color(white: 0.6))
                .padding(.top, 1)
            }
        }
    }

    /// Opens the full review editor window. Kept quiet (icon-first) so the two
    /// real verdicts — Send / Don't send in the stage's actions column — stay the
    /// visual anchors of the ask.
    private var expandButton: some View {
        Button(action: onExpand) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 8.5, weight: .bold))
                Text("Edit")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(Color(white: 0.85))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.white.opacity(0.10)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            if isHovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
        .help("Open the message in the review editor")
    }

    private var channelGlyphName: String {
        switch sendReview.channel {
        case "email": return "envelope.fill"
        case "chat": return "bubble.left.fill"
        default: return "paperplane.fill"
        }
    }
}

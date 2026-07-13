//
//  NotchAgentsView.swift
//  Perch
//
//  The notch's Agents tab: one agent at a time on a focus stage — mesh-gradient
//  identity orb with its status (runtime / waiting) beneath it, a summarized
//  task title, and the current step — with a pager of colored dots to flip
//  between RUNNING agents only. A permanent bottom-left clock button opens a
//  vertical scroll of all previous runs (the history drawer). With nothing
//  running the stage is the "new agent" compose page (just a text box).
//  Confirmations surface inline as an amber Approve / Deny moment; a run that
//  ended by asking a question shows a reply box.
//

import AppKit
import SwiftUI

// MARK: - Pages

/// One page of the Agents tab's focus stage. Only live runs page — finished
/// runs live in the history drawer.
private enum AgentPage: Identifiable, Equatable {
    case live(BrowserSubagentRun)
    case newAgent

    var id: String {
        switch self {
        case .live(let run): return run.id
        case .newAgent: return "new-agent"
        }
    }

    static func == (lhs: AgentPage, rhs: AgentPage) -> Bool { lhs.id == rhs.id }
}

// MARK: - Stage metrics

/// Geometry every stage shares. The orbs cast a soft glow well past their own
/// bounds, so the stage has to reserve room for it on both sides of the clip:
/// `horizontalInset` keeps the orb far enough from the edge, `glowBleed` lets
/// whatever still spills render instead of being cut square.
private enum AgentStageMetrics {
    /// The widest shadow radius any stage puts on an orb (the live stage's
    /// breathing glow at its brightest). Everything else is sized from this.
    static let maxGlowRadius: CGFloat = 18
    /// The identity orb's diameter on a focus stage — the same on every page, so
    /// the orb never resizes or jumps as the tab pages between them.
    static let orbSize: CGFloat = 80
    /// How much room the status caption under the orb gets to wrap into. Wider
    /// than the orb on purpose; it overflows the column rather than widening it.
    static let statusWidth: CGFloat = 108
    static let horizontalInset: CGFloat = 8
    static let glowBleed: CGFloat = 12
    /// Every stage sits this far below the stage's centre line, so paging between
    /// a live agent and the composer never lifts or drops the row it's swapping.
    static let verticalOffset: CGFloat = 10
}

// MARK: - Task title summarization

/// Turns the user's raw prompt into a short display title — the tab never
/// shows the verbatim prompt. Strips leading filler ("please", "can you",
/// "hey perch"…), trailing politeness, and clamps to the first clause.
enum AgentTaskTitle {

    private static let leadingFillers = [
        "hey perch,", "hey perch", "perch,",
        "please", "kindly",
        "can you", "could you", "would you", "will you",
        "i want you to", "i need you to", "i'd like you to", "i would like you to",
        "help me", "go ahead and",
    ]

    private static let trailingFillers = [
        "for me", "please", "thanks", "thank you",
    ]

    static func summarize(_ task: String) -> String {
        var title = task.trimmingCharacters(in: .whitespacesAndNewlines)

        // Peel leading filler phrases (repeatedly — "hey perch, can you please…").
        var didStrip = true
        while didStrip {
            didStrip = false
            for filler in leadingFillers {
                if title.lowercased().hasPrefix(filler + " ") || title.lowercased() == filler {
                    title = String(title.dropFirst(filler.count))
                        .trimmingCharacters(in: .whitespaces)
                    didStrip = true
                }
            }
        }

        // Keep only the first clause/sentence.
        if let clauseEnd = title.firstIndex(where: { ".!?\n;".contains($0) }) {
            title = String(title[..<clauseEnd])
        }

        // Peel trailing politeness.
        var didStripTrailing = true
        while didStripTrailing {
            didStripTrailing = false
            title = title.trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
            for filler in trailingFillers where title.lowercased().hasSuffix(" " + filler) {
                title = String(title.dropLast(filler.count + 1))
                didStripTrailing = true
            }
        }

        // Clamp to a scannable length (the generated title that replaces this
        // fallback is 2–4 words; stay in that neighborhood).
        let words = title.split(separator: " ")
        if words.count > 5 {
            title = words.prefix(5).joined(separator: " ") + "…"
        }

        guard let firstCharacter = title.first else { return task }
        return firstCharacter.uppercased() + title.dropFirst()
    }
}

// MARK: - Tab view

struct NotchAgentsView: View {
    @ObservedObject var subagentManager: BrowserSubagentManager
    @ObservedObject var historyStore: AgentRunHistoryStore
    /// Owns the connect flow for a run blocked on `connect_app`. Observed here (not
    /// just in the stage) so the tab can page to the agent that's asking.
    @ObservedObject var connectionOfferCoordinator: ServiceConnectionOfferCoordinator
    @EnvironmentObject var companionManager: CompanionManager

    @State private var selectedPageID: String?
    /// Which edges the stage slides in from / out to. Set before any change
    /// that swaps the stage, so the motion always matches the control that
    /// caused it: the pager jump's direction, or — for history — forward to
    /// the right on open and back in from the left on close, mirroring the
    /// button's chevron.
    @State private var insertionEdge: Edge = .trailing
    @State private var removalEdge: Edge = .leading
    @State private var isHistoryOpen = false

    /// Live runs page; with nothing running the compose page IS the tab.
    ///
    /// Two kinds of terminal run still hold the stage, because both are still waiting
    /// on the user: a `.needsInput` run wants an answer, and a `.done` run holding a
    /// deliverable wants them to open it. `CompanionManager` prunes each once the user
    /// has dealt with it; every other terminal run is gone before it can page here.
    private var pages: [AgentPage] {
        let stageRuns = subagentManager.runs.filter { run in
            !run.isTerminal
                || run.subagentState == .needsInput
                || run.isAwaitingDeliverableReview
        }
        if stageRuns.isEmpty { return [.newAgent] }
        return stageRuns.map(AgentPage.live) + [.newAgent]
    }

    /// The page currently on stage: the explicit selection when it still
    /// exists, else the first agent that needs the user, else the first page.
    private var selectedPage: AgentPage {
        let allPages = pages
        if let selectedPageID,
           let selected = allPages.first(where: { $0.id == selectedPageID }) {
            return selected
        }
        if let needy = subagentManager.runs.first(where: { $0.needsUserConfirmation }) {
            return .live(needy)
        }
        return allPages[0]  // `.newAgent` is always present
    }

    var body: some View {
        let currentPage = selectedPage
        VStack(spacing: 4) {
            ZStack {
                if isHistoryOpen {
                    AgentHistoryListView(historyStore: historyStore)
                        .notchScrollRegion()
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                } else {
                    stage(for: currentPage)
                        .id(currentPage.id)
                        .transition(
                            .asymmetric(
                                insertion: .move(edge: insertionEdge).combined(with: .opacity),
                                removal: .move(edge: removalEdge).combined(with: .opacity)
                            )
                        )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The clip exists to contain the page-slide transitions — but a clip at
            // the content bounds also guillotines anything soft that lives at the
            // edge (the orbs' glows are wider than the padding they sit in). Bleed
            // the clip rect outward by the widest glow a stage can throw: pages
            // still slide in from beyond it, halos no longer meet a straight edge.
            .clipShape(Rectangle().inset(by: -AgentStageMetrics.glowBleed))
            // Two-finger swipe pages the stage the same way the dots do — the
            // dots are a pager, and a pager on a Mac should answer the trackpad.
            // Stood down over the history drawer, which scrolls its own content.
            .horizontalSwipeGesture(isEnabled: !isHistoryOpen && pages.count > 1) { direction in
                switch direction {
                case .left: selectPage(offsetBy: 1, from: currentPage)
                case .right: selectPage(offsetBy: -1, from: currentPage)
                }
            }

            bottomBar(currentPage: currentPage)
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A run just hit a `connect_app` gate: bring ITS page on stage (leaving the
        // history drawer if it's covering it), so the connect card the agent is
        // blocked on is the thing the user is looking at. Landing on the tab isn't
        // enough — the user may have paged to another agent.
        .onChange(of: connectionOfferCoordinator.agentRequestSubagentId) { _, gatedRunID in
            guard let gatedRunID,
                  let gatedPage = pages.first(where: { $0.id == gatedRunID }) else { return }
            withAnimation(.smooth(duration: 0.3)) { isHistoryOpen = false }
            select(gatedPage, from: selectedPage)
        }
        // An agent just finished something the user can open. The notch has popped
        // itself onto this tab — bring the FINISHED agent's page on stage (same reason
        // as the connect gate above: landing on the tab isn't enough if the user had
        // paged elsewhere), so the "Open" button is what they're looking at.
        .onChange(of: companionManager.finishedRunAwaitingReview) { _, finishedRunID in
            guard let finishedRunID,
                  let finishedPage = pages.first(where: { $0.id == finishedRunID }) else { return }
            withAnimation(.smooth(duration: 0.3)) { isHistoryOpen = false }
            select(finishedPage, from: selectedPage)
        }
    }

    // MARK: Stage

    @ViewBuilder
    private func stage(for page: AgentPage) -> some View {
        switch page {
        case .live(let run):
            AgentLiveStageView(
                run: run,
                connectionOfferCoordinator: connectionOfferCoordinator,
                onApprove: { approved in respond(to: run, approved: approved) },
                onSendReviewRespond: { approved in respondToSendReview(of: run, approved: approved) },
                onExpandSendReview: { expandSendReview(of: run) },
                onCancel: { cancel(run) },
                onOpenDeliverable: { openDeliverable(of: run) },
                onReply: { reply in companionManager.sendTypedMessage(reply) }
            )
        case .newAgent:
            AgentComposeStageView(onSubmit: startAgent)
        }
    }

    // MARK: Bottom bar — history button (permanent, bottom-right) + pager

    private func bottomBar(currentPage: AgentPage) -> some View {
        ZStack {
            if pages.count > 1 && !isHistoryOpen {
                pager(currentPage: currentPage)
            }
            HStack {
                Spacer()
                historyButton
            }
        }
        // Tall enough to seat the history pill (which matches the header's
        // 30pt settings button) without it bleeding into the stage above.
        .frame(height: 30)
    }

    private var historyButton: some View {
        ExpandingPillButton(
            icon: isHistoryOpen ? "chevron.left" : "clock.arrow.circlepath",
            label: isHistoryOpen ? "Back" : "History",
            iconSize: 13,
            height: 30,
            labelColor: isHistoryOpen ? .white : Color(white: 0.75),
            fill: Color.white.opacity(isHistoryOpen ? 0.14 : 0.07)
        ) {
            toggleHistory()
        }
        .help(isHistoryOpen ? "Back to agents" : "Previous agents")
    }

    private func pager(currentPage: AgentPage) -> some View {
        HStack(spacing: 7) {
            ForEach(pages) { page in
                pagerDot(for: page, isSelected: page == currentPage)
                    .contentShape(Rectangle().inset(by: -4))
                    .onTapGesture { select(page, from: currentPage) }
            }
        }
    }

    @ViewBuilder
    private func pagerDot(for page: AgentPage, isSelected: Bool) -> some View {
        switch page {
        case .live(let run):
            AgentPagerDot(run: run, isSelected: isSelected)
        case .newAgent:
            ZStack {
                if isSelected {
                    Circle().fill(Color.white.opacity(0.14)).frame(width: 16, height: 16)
                }
                Image(systemName: "plus")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(isSelected ? .white : .gray)
            }
            .frame(width: 16, height: 16)
        }
    }

    // MARK: Actions

    private func select(_ page: AgentPage, from currentPage: AgentPage) {
        guard page != currentPage else { return }
        let allPages = pages
        let targetIndex = allPages.firstIndex(of: page) ?? 0
        let currentIndex = allPages.firstIndex(of: currentPage) ?? 0
        let edge: Edge = targetIndex > currentIndex ? .trailing : .leading
        insertionEdge = edge
        removalEdge = edge.opposite
        withAnimation(.smooth(duration: 0.35)) {
            selectedPageID = page.id
        }
    }

    /// Steps one page along the pager. Clamped at both ends rather than
    /// wrapping — a swipe past the last page should feel like the end of the
    /// stack, not teleport back to the first agent.
    private func selectPage(offsetBy offset: Int, from currentPage: AgentPage) {
        let allPages = pages
        guard let currentIndex = allPages.firstIndex(of: currentPage) else { return }
        let targetIndex = currentIndex + offset
        guard allPages.indices.contains(targetIndex) else { return }
        select(allPages[targetIndex], from: currentPage)
    }

    /// History is one step "forward" of the agent stage: opening pushes the
    /// stage off to the left while history enters from the right; closing
    /// walks it back, the stage returning from the left the way the back
    /// chevron points.
    private func toggleHistory() {
        if isHistoryOpen {
            insertionEdge = .leading
        } else {
            removalEdge = .leading
        }
        withAnimation(.smooth(duration: 0.3)) { isHistoryOpen.toggle() }
    }

    private func startAgent(_ task: String, previewSeed: String) {
        Task { @MainActor in
            guard let run = await subagentManager.startTask(task) else { return }
            // The orb the user typed to becomes the agent's orb.
            run.adoptGradientSeed(previewSeed)
            insertionEdge = .leading
            withAnimation(.smooth(duration: 0.35)) {
                selectedPageID = run.id
            }
        }
    }

    private func respond(to run: BrowserSubagentRun, approved: Bool) {
        Task { await subagentManager.respondToConfirmation(subagentId: run.id, approved: approved) }
    }

    /// Answers the final send-review gate from the stage card — the draft goes
    /// exactly as previewed (edits are made in the review editor window instead).
    private func respondToSendReview(of run: BrowserSubagentRun, approved: Bool) {
        Task {
            await subagentManager.respondToSendReview(subagentId: run.id, approved: approved)
        }
    }

    /// Opens the floating review editor with the full editable draft.
    private func expandSendReview(of run: BrowserSubagentRun) {
        SendReviewEditorWindowController.shared.present(
            run: run, subagentManager: subagentManager
        )
    }

    private func cancel(_ run: BrowserSubagentRun) {
        Task { await subagentManager.cancel(subagentId: run.id) }
    }

    /// Opens what the finished agent made. That also retires the run — the user has
    /// seen their work, so the card's job is done and it belongs in history now (where
    /// the same "Open" button lives on).
    private func openDeliverable(of run: BrowserSubagentRun) {
        // Page back to whatever remains BEFORE the run disappears from `pages`, so the
        // stage slides to its neighbour instead of snapping.
        insertionEdge = .leading
        removalEdge = .trailing
        withAnimation(.smooth(duration: 0.35)) {
            companionManager.openDeliverable(for: run)
        }
    }
}

extension Edge {
    fileprivate var opposite: Edge {
        switch self {
        case .leading: return .trailing
        case .trailing: return .leading
        case .top: return .bottom
        case .bottom: return .top
        }
    }
}

/// A pager dot for one live run — its own view so it can observe the run and
/// glow amber the moment the agent needs the user.
private struct AgentPagerDot: View {
    @ObservedObject var run: BrowserSubagentRun
    let isSelected: Bool

    var body: some View {
        let identityColor = AgentGradientOrb.identityColor(for: run.gradientSeed)
        let needsUser = run.needsUserConfirmation
        Capsule()
            .fill(AgentGradientOrb.identityGradient(for: run.gradientSeed))
            .frame(width: isSelected ? 18 : 6, height: 6)
            .shadow(
                color: needsUser
                    ? DS.Colors.warning.opacity(0.9)
                    : identityColor.opacity(isSelected ? 0.6 : 0),
                radius: needsUser ? 5 : 4
            )
    }
}

// MARK: - Live agent stage

private struct AgentLiveStageView: View {
    @ObservedObject var run: BrowserSubagentRun
    /// The connect engine. When THIS run's task is blocked on `connect_app`, its
    /// offer renders in the middle of this stage — the agent that needs the app is
    /// the one that asks for it — instead of on the notch home.
    @ObservedObject var connectionOfferCoordinator: ServiceConnectionOfferCoordinator
    @ObservedObject private var titleService = AgentTitleService.shared
    let onApprove: (Bool) -> Void
    /// The user's verdict on the FINAL send-review gate (Send / Don't send). The
    /// draft goes exactly as previewed — edits happen in the review editor window.
    let onSendReviewRespond: (Bool) -> Void
    /// Opens the review editor window with the full editable draft.
    let onExpandSendReview: () -> Void
    let onCancel: () -> Void
    /// Opens the hard output this run produced. Only ever called for a finished run
    /// holding a deliverable — the state whose card shows "Open" instead of "Cancel".
    let onOpenDeliverable: () -> Void
    let onReply: (String) -> Void

    /// Drives the working orb's breathing glow (same candle-flame loop as the
    /// design system's primary button).
    @State private var glowIsBright = false

    private var identityColor: Color { AgentGradientOrb.identityColor(for: run.gradientSeed) }

    /// This run's connect card, or `nil` when it isn't the one asking.
    private var connectionOffer: ServiceConnectionOffer? {
        connectionOfferCoordinator.agentStageOffer(forSubagentId: run.id)
    }

    private var taskTitle: String { titleService.title(for: run.taskDescription) }

    var body: some View {
        HStack(spacing: 16) {
            orbColumn
            middleBand
            Spacer(minLength: 8)
            if let latestFrame = run.latestFrame {
                liveFrameThumbnail(latestFrame)
            }
            actionsColumn
        }
        .padding(.horizontal, AgentStageMetrics.horizontalInset)
        .frame(maxHeight: .infinity)
        .offset(y: AgentStageMetrics.verticalOffset)
        // The whole stage re-lays-out when the connect card takes the middle (the
        // title slides under the orb), so animate on the offer's presence and on
        // the connect lifecycle that morphs the card in place. The send-review
        // card takes the middle band the same way.
        .animation(.smooth(duration: 0.34), value: connectionOffer)
        .animation(.smooth(duration: 0.34), value: run.pendingSendReview)
        .animation(.smooth(duration: 0.28), value: connectionOfferCoordinator.connectState)
        .onAppear {
            withAnimation(.easeInOut(duration: 2.5).repeatForever(autoreverses: true)) {
                glowIsBright = true
            }
        }
    }

    /// The orb with its status directly beneath it — the current step while
    /// working ("Working", "Opening window"), amber "waiting" while paused on
    /// the user, and the task title while the connect card owns the middle band
    /// (the title has to live somewhere, and under the orb it stays with its agent).
    private var orbColumn: some View {
        return VStack(spacing: 6) {
            AgentGradientOrb(seed: run.gradientSeed, size: AgentStageMetrics.orbSize)
                .shadow(color: orbGlowColor.opacity(orbGlowOpacity), radius: orbGlowRadius)
            statusUnderOrb
                .frame(width: AgentStageMetrics.statusWidth)
        }
        // The status label is wider than the orb so it has room to wrap — but it
        // must not be what decides where the orb sits. Pin the column to the orb's
        // own width and let the label spill symmetrically past it, so the orb lands
        // at the same x on every stage instead of being nudged right by its caption.
        .frame(width: AgentStageMetrics.orbSize)
    }

    /// Status is what the glow says (amber = needs you); identity is what the orb
    /// itself says. A working agent breathes, a finished one settles — a card that
    /// keeps pulsing after the work is done reads as still running.
    private var orbGlowColor: Color {
        run.needsUserConfirmation ? DS.Colors.warning : identityColor
    }

    private var orbGlowOpacity: Double {
        if run.isAwaitingDeliverableReview { return 0.45 }
        return glowIsBright ? 0.5 : 0.25
    }

    private var orbGlowRadius: CGFloat {
        if run.isAwaitingDeliverableReview { return AgentStageMetrics.maxGlowRadius * 0.8 }
        return glowIsBright
            ? AgentStageMetrics.maxGlowRadius
            : AgentStageMetrics.maxGlowRadius * 0.6
    }

    @ViewBuilder
    private var statusUnderOrb: some View {
        if connectionOffer != nil || run.pendingSendReview != nil {
            Text(taskTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(white: 0.92))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .help(run.taskDescription)
                .transition(.opacity.combined(with: .move(edge: .top)))
        } else if run.needsUserConfirmation {
            Text("waiting")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(DS.Colors.warningText)
        } else if run.isAwaitingDeliverableReview {
            // The run's last step already says what it made ("Created Google Doc") —
            // green it and check it so the stage reads as finished at a glance, rather
            // than as one more grey step in a run that's still going.
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 9, weight: .bold))
                Text(run.steps.last?.label ?? "Done")
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(DS.Colors.success)
        } else {
            Text(run.steps.last?.label ?? run.subagentState.displayName)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color(white: 0.55))
                .lineLimit(1)
        }
    }

    /// The stage's middle section: normally the task title (+ any inline ask), the
    /// send-review preview while this run is paused at the final send gate, and
    /// the connect card while it's blocked on an app it needs.
    @ViewBuilder
    private var middleBand: some View {
        if let sendReview = run.pendingSendReview {
            // Same takeover as the connect card: the message about to leave is the
            // stage's subject while the run is blocked on the user's verdict.
            AgentSendReviewCardView(
                sendReview: sendReview,
                identityColor: identityColor,
                onExpand: onExpandSendReview
            )
            .frame(maxWidth: .infinity, alignment: .center)
            .transition(
                .opacity.combined(with: .move(edge: .bottom))
                    .combined(with: .scale(scale: 0.94))
            )
        } else if let connectionOffer {
            // The card is the stage's subject while it's up — center it in the band
            // the orb and the actions cluster leave, rather than letting it hang off
            // the orb like the (left-aligned) title it replaced.
            AgentConnectCardView(
                offer: connectionOffer,
                connectState: connectionOfferCoordinator.connectState,
                identityColor: identityColor,
                onConnect: { connectionOfferCoordinator.acceptCurrentOffer() },
                onDecline: { connectionOfferCoordinator.dismissCurrentOffer() }
            )
            .frame(maxWidth: .infinity, alignment: .center)
            .transition(
                .opacity.combined(with: .move(edge: .bottom))
                    .combined(with: .scale(scale: 0.94))
            )
        } else {
            copyColumn
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .leading)))
        }
    }

    private var copyColumn: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(taskTitle)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .help(run.taskDescription)
                .animation(.smooth(duration: 0.25), value: titleService.generatedTitles[run.taskDescription])
            if let confirmation = run.pendingConfirmation {
                Text(confirmation.description)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(white: 0.9))
                    .lineLimit(2)
            } else if run.subagentState == .needsInput, let question = run.resultSummary {
                Text(question)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(white: 0.9))
                    .lineLimit(2)
            }
            if run.subagentState == .needsInput {
                AgentReplyField(placeholder: "Answer the agent…", onSubmit: onReply)
            }
        }
    }

    /// Live elapsed time, shown beside the cancel button — deliberately quieter
    /// than the button so the cluster has one anchor.
    private var runtimeLabel: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            Text(Self.runtimeString(timeline.date.timeIntervalSince(run.startedAt)))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color(white: 0.42))
                .monospacedDigit()
        }
    }

    private func liveFrameThumbnail(_ frame: NSImage) -> some View {
        Image(nsImage: frame)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: 96, height: 58)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            )
    }

    @ViewBuilder
    private var actionsColumn: some View {
        if run.pendingSendReview != nil {
            // The final send gate's two verdicts, as bare icon circles (the picked
            // super-simple notch design): green check = send the draft exactly as
            // previewed, ✕ = don't send. Editing happens in the review window (the
            // card's amber pencil), which carries its own Send.
            VStack(alignment: .center, spacing: 8) {
                AgentVerdictCircleButton(
                    systemImageName: "checkmark",
                    glyphColor: Color(red: 0.02, green: 0.07, blue: 0.04),
                    fill: DS.Colors.success,
                    action: { onSendReviewRespond(true) }
                )
                .help("Send it")
                AgentVerdictCircleButton(
                    systemImageName: "xmark",
                    glyphColor: Color(white: 0.91),
                    fill: Color.white.opacity(0.12),
                    action: { onSendReviewRespond(false) }
                )
                .help("Don't send")
            }
        } else if run.pendingConfirmation != nil {
            VStack(alignment: .trailing, spacing: 6) {
                AgentPillButton(
                    label: "Approve",
                    textColor: .black,
                    fill: AnyShapeStyle(DS.Colors.warning),
                    action: { onApprove(true) }
                )
                AgentPillButton(
                    label: "Deny",
                    textColor: .white,
                    fill: AnyShapeStyle(Color.white.opacity(0.14)),
                    action: { onApprove(false) }
                )
            }
        } else if run.isAwaitingDeliverableReview {
            // The run is over and it MADE something. There is nothing left to cancel,
            // so the ✕ gives way to the only action that matters: see the work. Filled
            // in the agent's own identity color — this is that agent handing its
            // deliverable over, and the button is the last thing it does.
            openDeliverableButton
        } else {
            // One horizontal cluster: the button anchors it, the runtime reads
            // as its quiet metadata rather than a floating headline.
            HStack(spacing: 10) {
                runtimeLabel
                ExpandingPillButton(
                    icon: "xmark",
                    label: "Cancel",
                    action: onCancel
                )
                .help("Stop this agent")
            }
        }
    }

    /// Just "Open" — the status under the orb already names what was made ("Created
    /// Google Doc"), so naming it again on the button is redundant.
    private var openDeliverableButton: some View {
        AgentPillButton(
            label: "Open",
            textColor: NotchAccentColor.labelColor(on: identityColor),
            fill: AnyShapeStyle(identityColor),
            action: onOpenDeliverable
        )
        .help(run.finalUrl?.absoluteString ?? "Open what this agent made")
        .transition(.opacity.combined(with: .scale(scale: 0.9)))
    }

    static func runtimeString(_ elapsed: TimeInterval) -> String {
        let totalSeconds = max(0, Int(elapsed))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 { return String(format: "%dh %02dm", hours, minutes) }
        if minutes > 0 { return String(format: "%dm %02ds", minutes, seconds) }
        return "\(seconds)s"
    }
}

// MARK: - Connect card (an agent's `connect_app` gate)

/// The connect card for a run blocked on an app it needs — it takes over the middle
/// band of that agent's stage (the task title moves under the orb) so the ask lands
/// on the agent that raised it, never on a disconnected home-page popup.
///
/// The sidecar is BLOCKED on this: "Connect" runs the OAuth flow (the coordinator's
/// connector opens it in the user's browser and polls), "Not now" declines and the
/// task is abandoned. Once the connect resolves, the card morphs in place through
/// Connecting… → Connected ✓ and the coordinator clears it after a short linger.
private struct AgentConnectCardView: View {
    let offer: ServiceConnectionOffer
    let connectState: ServiceConnectState
    /// The asking agent's identity color — the card is that agent's chrome.
    let identityColor: Color
    let onConnect: () -> Void
    let onDecline: () -> Void

    /// Drives the connecting glyph's pulse — the one moving part while the user is
    /// away in their browser finishing the OAuth.
    @State private var pulseIsBright = false

    private var isIdle: Bool { connectState == .idle }

    var body: some View {
        VStack(alignment: .center, spacing: 6) {
            HStack(spacing: 7) {
                statusGlyph
                Text(offer.headline(for: connectState))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .contentTransition(.opacity)
            }

            Text(offer.detail(for: connectState))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color(white: 0.68))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .contentTransition(.opacity)

            // Buttons only while the ask is live; once the connect is running the
            // coordinator drives the outcome and the card morphs in place.
            if isIdle {
                HStack(spacing: 7) {
                    AgentPillButton(
                        label: "Connect",
                        textColor: NotchAccentColor.labelColor(on: identityColor),
                        fill: AnyShapeStyle(identityColor),
                        action: onConnect
                    )
                    AgentPillButton(
                        label: "Not now",
                        textColor: .white,
                        fill: AnyShapeStyle(Color.white.opacity(0.14)),
                        action: onDecline
                    )
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .frame(maxWidth: 280)
    }

    /// One glyph carrying the connect lifecycle: an amber dot that breathes while the
    /// user is finishing the sign-in, resolving into a checkmark or a warning.
    @ViewBuilder
    private var statusGlyph: some View {
        switch connectState {
        case .idle:
            Image(systemName: "link")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(identityColor)
        case .connecting:
            Circle()
                .fill(identityColor)
                .frame(width: 8, height: 8)
                .scaleEffect(pulseIsBright ? 1.0 : 0.7)
                .opacity(pulseIsBright ? 1.0 : 0.45)
                .shadow(color: identityColor.opacity(pulseIsBright ? 0.8 : 0.2), radius: 5)
                .onAppear {
                    withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                        pulseIsBright = true
                    }
                }
                .onDisappear { pulseIsBright = false }
        case .connected:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(DS.Colors.success)
                .transition(.scale(scale: 0.5).combined(with: .opacity))
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(DS.Colors.destructiveText)
                .transition(.scale(scale: 0.5).combined(with: .opacity))
        }
    }
}

// MARK: - History drawer

/// Vertical scroll of all previous runs, grouped under the store's small-caps
/// date sections. Opened by the permanent bottom-left clock button.
private struct AgentHistoryListView: View {
    @ObservedObject var historyStore: AgentRunHistoryStore

    var body: some View {
        if historyStore.runs.isEmpty {
            Text("No previous agents yet")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(white: 0.45))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 4, pinnedViews: []) {
                    ForEach(historyStore.dateSections) { section in
                        Text(section.title)
                            .font(.system(size: 9, weight: .semibold))
                            .kerning(1.0)
                            .foregroundStyle(Color(white: 0.42))
                            .padding(.top, 5)
                            .padding(.leading, 4)
                        ForEach(section.runs) { record in
                            AgentHistoryRow(
                                record: record,
                                onDelete: {
                                    withAnimation(.smooth) {
                                        historyStore.deleteRun(id: record.id)
                                    }
                                }
                            )
                        }
                    }
                }
                .padding(.horizontal, 2)
            }
        }
    }
}

private struct AgentHistoryRow: View {
    let record: AgentRunRecord
    let onDelete: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            AgentGradientOrb(seed: record.gradientSeed ?? record.id.uuidString, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(record.shortTitle ?? AgentTaskTitle.summarize(record.taskDescription))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .help(record.taskDescription)
                HStack(spacing: 5) {
                    Image(systemName: record.didSucceed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(
                            record.didSucceed ? DS.Colors.success : DS.Colors.destructiveText
                        )
                    Text(Self.timeAgo(record.completedAt))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color(white: 0.5))
                    // The result text is noise for a successful run with a
                    // deliverable — surface it only when it matters (failures).
                    if !record.didSucceed, !record.resultSummary.isEmpty {
                        Text(record.resultSummary)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color(white: 0.5))
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 8)
            // A past run's hard output stays one click away for as long as the run is
            // in history — the same "Open" it offered on the stage, so a user who
            // closed the notch before opening it hasn't lost it.
            if let urlString = record.finalUrlString, let url = URL(string: urlString) {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    HStack(spacing: 4) {
                        Text("Open")
                            .font(.system(size: 10, weight: .semibold))
                            .fixedSize()
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 7, weight: .bold))
                    }
                    .foregroundStyle(DS.Colors.info)
                }
                .buttonStyle(.plain)
                .agentPointingHandCursor()
                .help(record.deliverableLabel.map { "Open the \($0) this agent made" }
                    ?? "Open what this agent made")
            }
            Button(action: onDelete) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color(white: isHovered ? 0.9 : 0.4))
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .agentPointingHandCursor()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.white.opacity(isHovered ? 0.07 : 0.03))
        )
        .onHover { isHovered = $0 }
    }

    private static func timeAgo(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - New-agent stage

private struct AgentComposeStageView: View {
    /// Called with the task text and the preview orb's seed, so the spawned
    /// run can adopt the exact orb the user typed to.
    let onSubmit: (_ task: String, _ previewSeed: String) -> Void

    @State private var draft = ""
    @FocusState private var isFieldFocused: Bool
    /// Each visit to the compose page rolls a fresh identity — a preview of
    /// "your next agent" rather than an empty placeholder. (The real run gets
    /// its own id-derived orb once the sidecar spawns it.)
    @State private var previewSeed = UUID().uuidString

    var body: some View {
        HStack(spacing: 16) {
            AgentGradientOrb(seed: previewSeed, size: AgentStageMetrics.orbSize)
                .shadow(
                    color: AgentGradientOrb.identityColor(for: previewSeed).opacity(0.3),
                    radius: 14
                )
            composeField
        }
        .padding(.horizontal, AgentStageMetrics.horizontalInset)
        .frame(maxHeight: .infinity)
        // Sits below the stage's centre line — the row reads as anchored to the
        // composer rather than floating mid-tab.
        .offset(y: AgentStageMetrics.verticalOffset)
        .onAppear {
            previewSeed = UUID().uuidString
            // The notch window normally refuses key focus; ask the app to grant
            // it, then assert field focus once the window can actually take it —
            // now, next runloop, and after the page-switch animation settles.
            NotificationCenter.default.post(name: .perchAgentsInputFocusNeeded, object: nil)
            isFieldFocused = true
            DispatchQueue.main.async { isFieldFocused = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                NotificationCenter.default.post(name: .perchAgentsInputFocusReassert, object: nil)
                isFieldFocused = true
            }
        }
        .onDisappear {
            NotificationCenter.default.post(name: .perchAgentsInputFocusEnded, object: nil)
        }
    }

    private var composeField: some View {
        HStack(spacing: 10) {
            TextField("Describe a task…", text: $draft)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .focused($isFieldFocused)
                .onSubmit(submit)
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(
                        Circle().fill(
                            draft.isEmpty
                                ? AnyShapeStyle(Color.white.opacity(0.12))
                                : AnyShapeStyle(DS.Colors.accent)
                        )
                    )
            }
            .buttonStyle(.plain)
            .disabled(draft.isEmpty)
        }
        .padding(.leading, 16)
        .padding(.trailing, 7)
        .frame(height: 44)
        .background(
            Capsule().fill(Color(hex: "131517"))
        )
        .overlay(
            Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        // A click anywhere in the pill re-applies the window's key-focus grant —
        // recovers the cases where the grant raced the page-switch animation.
        .simultaneousGesture(
            TapGesture().onEnded {
                NotificationCenter.default.post(name: .perchAgentsInputFocusReassert, object: nil)
                isFieldFocused = true
            }
        )
    }

    private func submit() {
        let task = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { return }
        draft = ""
        onSubmit(task, previewSeed)
    }
}

// MARK: - Shared pieces

/// A one-line reply field for a run that ended by asking a question.
private struct AgentReplyField: View {
    let placeholder: String
    let onSubmit: (String) -> Void

    @State private var draft = ""
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            TextField(placeholder, text: $draft)
                .textFieldStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white)
                .focused($isFieldFocused)
                .onSubmit(submit)
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(DS.Colors.accent))
            }
            .buttonStyle(.plain)
            .disabled(draft.isEmpty)
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(height: 26)
        .frame(maxWidth: 240)
        .background(Capsule().fill(Color(hex: "131517")))
        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
        .simultaneousGesture(
            TapGesture().onEnded {
                NotificationCenter.default.post(name: .perchAgentsInputFocusReassert, object: nil)
                isFieldFocused = true
            }
        )
        .onAppear {
            NotificationCenter.default.post(name: .perchAgentsInputFocusNeeded, object: nil)
            isFieldFocused = true
            DispatchQueue.main.async { isFieldFocused = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                NotificationCenter.default.post(name: .perchAgentsInputFocusReassert, object: nil)
                isFieldFocused = true
            }
        }
        .onDisappear {
            NotificationCenter.default.post(name: .perchAgentsInputFocusEnded, object: nil)
        }
    }

    private func submit() {
        let reply = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty else { return }
        draft = ""
        onSubmit(reply)
    }
}

/// A bare circular icon verdict (the send gate's ✓ / ✕) — the icon-only sibling
/// of `AgentPillButton` for asks whose two answers need no words.
private struct AgentVerdictCircleButton: View {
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
        .agentPointingHandCursor()
    }
}

private struct AgentPillButton: View {
    let label: String
    let textColor: Color
    let fill: AnyShapeStyle
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(textColor)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Capsule().fill(fill))
        }
        .buttonStyle(.plain)
        .agentPointingHandCursor()
    }
}

/// An icon button that springs open into an icon + label pill on hover
/// (✕ → "Cancel", clock → "History").
private struct ExpandingPillButton: View {
    let icon: String
    let label: String
    var iconSize: CGFloat = 9
    var height: CGFloat = 26
    var labelColor: Color = .white
    var fill: Color = Color.white.opacity(0.10)
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: iconSize, weight: .bold))
                if isHovered {
                    Text(label)
                        .font(.system(size: 11, weight: .semibold))
                        .fixedSize()
                        .transition(
                            .opacity.combined(with: .move(edge: .leading))
                                .combined(with: .scale(scale: 0.8, anchor: .leading))
                        )
                }
            }
            .foregroundStyle(labelColor)
            .padding(.horizontal, isHovered ? 12 : 0)
            .frame(minWidth: height)
            .frame(height: height)
            .background(Capsule().fill(fill))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            // `.smooth` — a spring with zero bounce: the pill settles at its
            // open width instead of overshooting and wobbling back.
            withAnimation(.smooth(duration: 0.22)) {
                isHovered = hovering
            }
        }
        .agentPointingHandCursor()
    }
}

extension View {
    /// Pointer feedback for the tab's buttons (the composer's equivalent
    /// helper is fileprivate to its own file).
    fileprivate func agentPointingHandCursor() -> some View {
        onHover { isHovering in
            if isHovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
    }
}

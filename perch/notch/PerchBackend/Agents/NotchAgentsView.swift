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
    @EnvironmentObject var companionManager: CompanionManager

    @State private var selectedPageID: String?
    /// Which edge the incoming page slides in from (set from the direction of
    /// the pager jump before the selection changes).
    @State private var insertionEdge: Edge = .trailing
    @State private var isHistoryOpen = false

    /// Live runs page; with nothing running the compose page IS the tab.
    /// A `.needsInput` run is technically terminal but is waiting on the
    /// user's reply, so it stays on stage until answered or pruned.
    private var pages: [AgentPage] {
        let liveRuns = subagentManager.runs.filter {
            !$0.isTerminal || $0.subagentState == .needsInput
        }
        if liveRuns.isEmpty { return [.newAgent] }
        return liveRuns.map(AgentPage.live) + [.newAgent]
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
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    stage(for: currentPage)
                        .id(currentPage.id)
                        .transition(
                            .asymmetric(
                                insertion: .move(edge: insertionEdge).combined(with: .opacity),
                                removal: .move(edge: insertionEdge.opposite).combined(with: .opacity)
                            )
                        )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            bottomBar(currentPage: currentPage)
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Stage

    @ViewBuilder
    private func stage(for page: AgentPage) -> some View {
        switch page {
        case .live(let run):
            AgentLiveStageView(
                run: run,
                onApprove: { approved in respond(to: run, approved: approved) },
                onCancel: { cancel(run) },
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
        .frame(height: 18)
    }

    private var historyButton: some View {
        ExpandingPillButton(
            icon: isHistoryOpen ? "chevron.down" : "clock.arrow.circlepath",
            label: isHistoryOpen ? "Back" : "History",
            iconSize: 11,
            height: 22,
            labelColor: isHistoryOpen ? .white : Color(white: 0.75),
            fill: Color.white.opacity(isHistoryOpen ? 0.14 : 0.07)
        ) {
            withAnimation(.smooth(duration: 0.3)) { isHistoryOpen.toggle() }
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
        insertionEdge = targetIndex > currentIndex ? .trailing : .leading
        withAnimation(.smooth(duration: 0.35)) {
            selectedPageID = page.id
        }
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

    private func cancel(_ run: BrowserSubagentRun) {
        Task { await subagentManager.cancel(subagentId: run.id) }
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
    @ObservedObject private var titleService = AgentTitleService.shared
    let onApprove: (Bool) -> Void
    let onCancel: () -> Void
    let onReply: (String) -> Void

    /// Drives the working orb's breathing glow (same candle-flame loop as the
    /// design system's primary button).
    @State private var glowIsBright = false

    private var identityColor: Color { AgentGradientOrb.identityColor(for: run.gradientSeed) }

    var body: some View {
        HStack(spacing: 16) {
            orbColumn
            copyColumn
            Spacer(minLength: 8)
            if let latestFrame = run.latestFrame {
                liveFrameThumbnail(latestFrame)
            }
            actionsColumn
        }
        .padding(.horizontal, 6)
        .frame(maxHeight: .infinity)
        .onAppear {
            withAnimation(.easeInOut(duration: 2.5).repeatForever(autoreverses: true)) {
                glowIsBright = true
            }
        }
    }

    /// The orb with its status directly beneath it — the current step while
    /// working ("Working", "Opening window"), amber "waiting" while paused on
    /// the user.
    private var orbColumn: some View {
        let glowColor = run.needsUserConfirmation
            ? DS.Colors.warning
            : identityColor
        return VStack(spacing: 6) {
            AgentGradientOrb(seed: run.gradientSeed, size: 80)
                .shadow(
                    color: glowColor.opacity(glowIsBright ? 0.5 : 0.25),
                    radius: glowIsBright ? 18 : 11
                )
            statusUnderOrb
        }
    }

    @ViewBuilder
    private var statusUnderOrb: some View {
        if run.needsUserConfirmation {
            Text("waiting")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(DS.Colors.warningText)
        } else {
            Text(run.steps.last?.label ?? run.subagentState.displayName)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color(white: 0.55))
                .lineLimit(1)
                .frame(width: 96)
        }
    }

    private var copyColumn: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(titleService.title(for: run.taskDescription))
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
        if run.pendingConfirmation != nil {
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
            if let urlString = record.finalUrlString, let url = URL(string: urlString) {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    HStack(spacing: 4) {
                        Text(record.deliverableLabel ?? "Open")
                            .font(.system(size: 10, weight: .semibold))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 7, weight: .bold))
                    }
                    .foregroundStyle(DS.Colors.info)
                }
                .buttonStyle(.plain)
                .agentPointingHandCursor()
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
            AgentGradientOrb(seed: previewSeed, size: 80)
                .shadow(
                    color: AgentGradientOrb.identityColor(for: previewSeed).opacity(0.3),
                    radius: 14
                )
            composeField
        }
        .padding(.horizontal, 6)
        .frame(maxHeight: .infinity)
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
            withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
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

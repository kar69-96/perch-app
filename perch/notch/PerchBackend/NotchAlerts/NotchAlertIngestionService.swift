//
//  NotchAlertIngestionService.swift
//  notch
//
//  Polls connected integrations for raw alert candidates and hands them to the
//  coordinator for agent evaluation. Read-only — never actuates.
//

import Foundation
import EventKit

@MainActor
final class NotchAlertIngestionService {

    // 1 hour, deliberately conservative: each poll with Gmail + Calendar
    // connected costs 2 Composio tool calls, and the Composio free tier is
    // 20,000 calls/month ACROSS ALL USERS (the project key is shared, held by
    // the Worker). At the original 180s this was ~19k calls/month per connected
    // user — a single user exhausted the whole tier. At 1 hour it is ~1k/month
    // per connected user, so ~20 connected users fit the free tier. Urgent
    // meeting alerts are unaffected: they come from local EventKit
    // (nativeEventKitCandidates), not Composio.
    private static let pollIntervalSeconds: TimeInterval = 3600
    /// Hard cap for calendar/eventkit candidates — only near-term starts are notch-worthy.
    private static let maxCalendarAlertLeadMinutes = 20
    private static let upcomingEventWindowMinutes = maxCalendarAlertLeadMinutes
    /// A meeting that JUST started still counts. Without this the alert would be dropped
    /// at the exact moment the notch auto-opens for the start (see
    /// NotchAlertAutoOpenScheduler) — and being two minutes late is when the nudge is
    /// worth most. Kept small so a long-running meeting doesn't nag.
    static let startedGraceMinutes = 5

    private let coordinator: NotchAlertCoordinator
    private let dataService: DashboardDataService
    private let manifestReader: ComposioManifestReader

    private var pollTask: Task<Void, Never>?

    init(
        coordinator: NotchAlertCoordinator,
        dataService: DashboardDataService = .shared,
        manifestReader: ComposioManifestReader = .standard()
    ) {
        self.coordinator = coordinator
        self.dataService = dataService
        self.manifestReader = manifestReader
    }

    func start() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.pollOnce()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.pollIntervalSeconds))
                guard !Task.isCancelled else { return }
                await self.pollOnce()
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Focus deliberately does NOT gate this. A focused user is not interrupted — the
    /// notch never opens itself (NotchAlertAutoOpenScheduler enforces that) — but the
    /// alert is still evaluated and held, so it is already there when they open the
    /// notch, and it can fire the instant Focus ends.
    func pollOnce() async {
        let candidates = await gatherCandidates()
        guard !candidates.isEmpty else { return }

        await coordinator.ingestAndEvaluate(candidates: candidates)
    }

    /// The next meeting the notch may open itself for — local EventKit only, so this is
    /// free to call on a short timer (the auto-open scheduler ticks every 30s).
    func nearestUpcomingMeeting() async -> UpcomingMeeting? {
        guard let event = await nearestRelevantEvent() else { return nil }
        return UpcomingMeeting(id: event.id, start: event.start)
    }

    private func gatherCandidates() async -> [NotchAlertCandidate] {
        let eventKitCandidates = await nativeEventKitCandidates()
        if let urgentMeeting = eventKitCandidates.first(where: isUrgentMeetingCandidate) {
            NSLog("[NotchAlert] urgent meeting candidate: \(urgentMeeting.title)")
            return [urgentMeeting]
        }

        var candidates: [NotchAlertCandidate] = []
        let manifest = manifestReader.currentState()
        let connectedSlugs = manifest.connectedToolkitSlugs

        if connectedSlugs.contains("gmail") {
            let emailPlan = DashboardWidgetFetchPlan(
                provider: .email,
                query: "is:important is:unread newer_than:1d",
                limit: 5,
                refreshCadenceSeconds: 180
            )
            let emailItems = await dataService.fetch(plan: emailPlan)
            candidates.append(contentsOf: emailItems.map { item in
                NotchAlertCandidate(
                    sourceFingerprint: "email|\(item.id)",
                    provider: "email",
                    title: item.title,
                    subtitle: item.subtitle,
                    detail: item.detail,
                    url: item.url,
                    timestamp: item.timestamp.map { ISO8601DateFormatter().string(from: $0) },
                    calendarName: nil
                )
            })
        }

        if connectedSlugs.contains("googlecalendar") {
            let calendarPlan = DashboardWidgetFetchPlan(
                provider: .calendar,
                query: "",
                limit: 8,
                refreshCadenceSeconds: 180
            )
            let calendarItems = await dataService.fetch(plan: calendarPlan)
            candidates.append(contentsOf: calendarItems.map { item in
                NotchAlertCandidate(
                    sourceFingerprint: "calendar|\(item.id)",
                    provider: "calendar",
                    title: item.title,
                    subtitle: item.subtitle,
                    detail: item.detail,
                    url: item.url,
                    timestamp: item.timestamp.map { ISO8601DateFormatter().string(from: $0) },
                    calendarName: nil
                )
            })
        }

        candidates.append(contentsOf: eventKitCandidates)

        var seenFingerprints = Set<String>()
        return candidates.filter { candidate in
            guard !seenFingerprints.contains(candidate.sourceFingerprint) else { return false }
            seenFingerprints.insert(candidate.sourceFingerprint)
            guard passesUrgencyGate(candidate) else { return false }
            return true
        }
    }

    /// Calendar items must start within the hard lead window (or have just started);
    /// email/other providers still go through the agent evaluator.
    private func passesUrgencyGate(_ candidate: NotchAlertCandidate) -> Bool {
        let calendarProviders: Set<String> = ["eventkit", "calendar"]
        guard calendarProviders.contains(candidate.provider) else { return true }

        guard let timestamp = candidate.timestamp,
              let startDate = ISO8601DateFormatter().date(from: timestamp)
        else { return false }

        return isWithinAlertWindow(startDate)
    }

    /// One window, used by every calendar gate here: from `startedGrace` minutes AFTER a
    /// meeting began, back out to `maxCalendarAlertLead` minutes BEFORE it does.
    private func isWithinAlertWindow(_ meetingStart: Date) -> Bool {
        let minutesUntilStart = meetingStart.timeIntervalSinceNow / 60.0
        return minutesUntilStart >= -Double(Self.startedGraceMinutes)
            && minutesUntilStart <= Double(Self.maxCalendarAlertLeadMinutes)
    }

    /// The one event both the candidate builder and the auto-open scheduler care about:
    /// the nearest non-all-day event inside the lead window (or one that just started).
    /// Single source of truth — two copies of this filter would drift.
    private func nearestRelevantEvent() async -> EventModel? {
        // Passive consumer: only surface calendar alerts when access is already
        // granted. Requesting here would pop the system calendar prompt at launch.
        // The proper place to ask is onboarding (or the Calendar view / Settings),
        // so when access is undetermined or denied we simply produce no candidates.
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }

        let calendarManager = CalendarManager.shared
        await calendarManager.updateCurrentDate(Date.now)

        let now = Date()
        guard let windowEnd = Calendar.current.date(
            byAdding: .minute,
            value: Self.upcomingEventWindowMinutes,
            to: now
        ) else { return nil }
        let windowStart = now.addingTimeInterval(-Double(Self.startedGraceMinutes) * 60)

        return calendarManager.events
            .filter { event in
                event.start >= windowStart && event.start <= windowEnd && !event.isAllDay
            }
            .sorted(by: { $0.start < $1.start })
            .first
    }

    private func nativeEventKitCandidates() async -> [NotchAlertCandidate] {
        guard let nearestUpcomingEvent = await nearestRelevantEvent() else { return [] }

        let eventStartTimeFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.timeStyle = .short
            formatter.dateStyle = .none
            return formatter
        }()

        return [nearestUpcomingEvent].map { event in
                let startTimeLabel = eventStartTimeFormatter.string(from: event.start)
                let meetingDetail = event.isMeeting
                    ? "Meeting with \(event.participants.count) participant(s)"
                    : event.location
                return NotchAlertCandidate(
                    sourceFingerprint: "eventkit|\(event.id)",
                    provider: "eventkit",
                    title: event.title,
                    subtitle: startTimeLabel,
                    detail: meetingDetail ?? event.notes,
                    url: event.url?.absoluteString,
                    timestamp: ISO8601DateFormatter().string(from: event.start),
                    calendarName: event.calendar.title
                )
            }
    }

    private func isUrgentMeetingCandidate(_ candidate: NotchAlertCandidate) -> Bool {
        guard candidate.provider == "eventkit",
              let timestamp = candidate.timestamp,
              let startDate = ISO8601DateFormatter().date(from: timestamp)
        else { return false }

        return isWithinAlertWindow(startDate)
    }
}
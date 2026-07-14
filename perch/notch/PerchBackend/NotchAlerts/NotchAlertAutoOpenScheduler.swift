//
//  NotchAlertAutoOpenScheduler.swift
//  notch
//
//  Decides when a meeting alert may OPEN the notch by itself.
//
//  Two moments per meeting: 15 minutes before it starts, and again at its start
//  time. Anything else the user finds by opening the notch themselves.
//
//  macOS Focus / Do Not Disturb gates ONLY this file. A focused user is never
//  interrupted — but the alert is still evaluated and held (see
//  NotchAlertCoordinator), so it is right there when they open the notch. A moment
//  skipped for Focus is NOT consumed, so the instant Focus ends, a still-due moment
//  fires: turn Focus off eight minutes before a meeting and the notch opens then.
//

import Combine
import Foundation

@MainActor
final class NotchAlertAutoOpenScheduler {

    /// The notch opens itself this long before a meeting starts, and again at the start.
    static let autoOpenLeadMinutes = 15
    /// A meeting that just started is still worth opening for — you are late, not done.
    /// Bounds how long a moment stays due (and matches the ingestion grace).
    static let startedGraceMinutes = NotchAlertIngestionService.startedGraceMinutes
    /// Local EventKit reads only — no model call, no Composio call, so this is free.
    private static let tickIntervalSeconds: TimeInterval = 30

    /// The two moments at which a meeting may open the notch.
    enum AutoOpenMoment: String, CaseIterable {
        case lead    // start − 15 min
        case start   // start

        func time(forMeetingStartingAt meetingStart: Date) -> Date {
            switch self {
            case .lead:
                return meetingStart.addingTimeInterval(
                    -Double(NotchAlertAutoOpenScheduler.autoOpenLeadMinutes) * 60
                )
            case .start:
                return meetingStart
            }
        }
    }

    private let focusMonitor: SystemFocusStatusMonitor
    private let nearestMeeting: () async -> UpcomingMeeting?
    private let ensureAlertReady: () async -> Void
    private let openNotch: () -> Void

    /// "<meeting id>|<moment>" for every moment already acted on. A moment skipped
    /// because Focus was on is deliberately absent, so it stays due.
    private var firedMoments: Set<String> = []
    private var tickTimer: Timer?
    private var focusSubscription: AnyCancellable?

    init(
        focusMonitor: SystemFocusStatusMonitor,
        nearestMeeting: @escaping () async -> UpcomingMeeting?,
        ensureAlertReady: @escaping () async -> Void,
        openNotch: @escaping () -> Void
    ) {
        self.focusMonitor = focusMonitor
        self.nearestMeeting = nearestMeeting
        self.ensureAlertReady = ensureAlertReady
        self.openNotch = openNotch
    }

    func start() {
        stop()

        tickTimer = Timer.scheduledTimer(
            withTimeInterval: Self.tickIntervalSeconds,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in await self?.evaluate() }
        }
        if let tickTimer {
            RunLoop.main.add(tickTimer, forMode: .common)
        }

        // Focus ending is its own trigger: a moment the user was too focused to be
        // shown is due the moment they are available again.
        focusSubscription = focusMonitor.$isFocusActive
            .removeDuplicates()
            .sink { [weak self] isFocusActive in
                guard !isFocusActive else { return }
                Task { @MainActor in await self?.evaluate() }
            }

        Task { await evaluate() }
    }

    func stop() {
        tickTimer?.invalidate()
        tickTimer = nil
        focusSubscription = nil
    }

    /// The moments that have come due for a meeting and have not been acted on.
    ///
    /// Pure so the policy can be reasoned about (and tested) without a clock, a
    /// calendar, or a notch: a moment is due once its time has passed, and stays due
    /// until the meeting is past the started-grace — which is what lets a Focus-skipped
    /// moment fire late rather than being lost.
    static func dueMoments(
        meetingStart: Date,
        meetingId: String,
        now: Date,
        firedMoments: Set<String>
    ) -> [AutoOpenMoment] {
        let staleAfter = meetingStart.addingTimeInterval(Double(startedGraceMinutes) * 60)
        guard now <= staleAfter else { return [] }

        return AutoOpenMoment.allCases.filter { moment in
            guard now >= moment.time(forMeetingStartingAt: meetingStart) else { return false }
            return !firedMoments.contains(key(meetingId: meetingId, moment: moment))
        }
    }

    static func key(meetingId: String, moment: AutoOpenMoment) -> String {
        "\(meetingId)|\(moment.rawValue)"
    }

    private func evaluate() async {
        guard let meeting = await nearestMeeting() else { return }

        let due = Self.dueMoments(
            meetingStart: meeting.start,
            meetingId: meeting.id,
            now: Date(),
            firedMoments: firedMoments
        )
        guard !due.isEmpty else { return }

        // Focused: leave every due moment unconsumed so it fires when Focus ends.
        guard !focusMonitor.isFocusActive else {
            NSLog("[NotchAlert] auto-open held for Focus (\(due.count) moment(s) still due)")
            return
        }

        // Consume every due moment, not just the one we act on: when both the lead and
        // the start moment came due while Focus was on, the user gets one open, not two.
        for moment in due {
            firedMoments.insert(Self.key(meetingId: meeting.id, moment: moment))
        }

        // Open with something in it: make sure the alert has been evaluated and held.
        await ensureAlertReady()

        NSLog("[NotchAlert] auto-open for \(meeting.id) — moments: \(due.map(\.rawValue))")
        openNotch()
    }
}

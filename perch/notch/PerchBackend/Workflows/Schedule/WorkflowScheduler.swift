//
//  WorkflowScheduler.swift
//  Perch
//
//  Fires saved workflow repeat-schedules: one repeating 30-second Timer
//  checks every schedule for due-ness and hands a due playbook to
//  WorkflowRunCoordinator.runStoredPlaybook (origin .schedule, so the
//  finished surface shows no follow-up buttons).
//
//  Policies (kept deliberately simple):
//  - Due-ness anchors on `lastFiredAt`, so a machine asleep through several
//    slots fires exactly once on wake — never a backfill loop.
//  - If Perch is busy (a demonstration, another run, or an undismissed
//    finished surface), the schedule is SKIPPED without marking fired; the
//    next tick retries, so it runs as soon as Perch is free.
//  - A schedule whose playbook file was deleted removes itself.
//
//  Owned by CompanionManager (started in start(), stopped in stop()).
//

import Foundation

@MainActor
final class WorkflowScheduler {

    static let tickIntervalSeconds: TimeInterval = 30

    private let scheduleStore: WorkflowScheduleStore
    private let playbookStore: WorkflowPlaybookStore
    private let workflowRunCoordinator: WorkflowRunCoordinator
    /// Where the sidecar keeps built projects, so a project schedule can check its target
    /// still exists and the reconciler can read what is declared.
    private let projectsDirectory: URL
    /// Fires one tick of a scheduled project, by slug. Injected rather than taking
    /// BrowserSubagentManager directly so this stays testable without the sidecar — and so
    /// the scheduler never learns what an RPC is.
    private let projectRunner: ((String) -> Void)?
    private var tickTimer: Timer?

    init(
        scheduleStore: WorkflowScheduleStore,
        workflowRunCoordinator: WorkflowRunCoordinator,
        playbookStore: WorkflowPlaybookStore = .standard(),
        projectsDirectory: URL = PerchSupportPaths.directory("projects"),
        projectRunner: ((String) -> Void)? = nil
    ) {
        self.scheduleStore = scheduleStore
        self.workflowRunCoordinator = workflowRunCoordinator
        self.playbookStore = playbookStore
        self.projectsDirectory = projectsDirectory
        self.projectRunner = projectRunner
    }

    func start() {
        guard tickTimer == nil else { return }
        let timer = Timer(
            timeInterval: Self.tickIntervalSeconds, repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.fireDueSchedules(now: Date())
            }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    func stop() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    /// Checks every schedule and fires what is due.
    ///
    /// Two lanes with different constraints share this loop:
    ///
    /// * **Playbooks** drive the user's actual screen through synthesized events, so only
    ///   one can run and only while Perch is idle. That lane keeps its serial `.idle`
    ///   guard and still starts at most one run per tick.
    /// * **Projects** run model-written code in the sidecar's sandbox — no screen, no
    ///   focus, and the sidecar is already happily concurrent. They need no busy gate, and
    ///   crucially they must not be BLOCKED by one: a five-minute monitor starved behind a
    ///   long-running playbook would silently stop checking, which is the failure a monitor
    ///   must never have (it looks exactly like "nothing has changed").
    func fireDueSchedules(now: Date) {
        for schedule in scheduleStore.schedules {
            let dueAnchor = schedule.lastFiredAt ?? schedule.createdAt
            let dueDate = schedule.nextFireDate(after: dueAnchor)
            guard dueDate <= now else { continue }

            guard targetStillExists(for: schedule) else {
                WorkflowDebugLog.log(
                    "scheduler: '\(schedule.playbookSlug)' no longer exists — removing schedule"
                )
                scheduleStore.remove(scheduleId: schedule.id)
                continue
            }

            switch schedule.kind {
            case .project:
                WorkflowDebugLog.log(
                    "scheduler: running project '\(schedule.playbookSlug)' "
                        + "(\(schedule.humanReadableDescription))"
                )
                scheduleStore.markFired(scheduleId: schedule.id, at: now)
                projectRunner?(schedule.playbookSlug)
                // `continue`, not `return`: several monitors may come due together, and
                // they do not contend for anything.
                continue

            case .playbook:
                guard workflowRunCoordinator.state == .idle else {
                    WorkflowDebugLog.log(
                        "scheduler: '\(schedule.playbookSlug)' due but Perch is busy — retrying next tick"
                    )
                    // Not marked fired, so it retries as soon as Perch is free. `continue`
                    // rather than `return` so a busy playbook cannot starve the project
                    // lane behind it.
                    continue
                }
                WorkflowDebugLog.log(
                    "scheduler: firing '\(schedule.playbookSlug)' (\(schedule.humanReadableDescription))"
                )
                scheduleStore.markFired(scheduleId: schedule.id, at: now)
                workflowRunCoordinator.runStoredPlaybook(
                    slug: schedule.playbookSlug, origin: .schedule
                )
                // One screen-driving run per tick, as before.
                return
            }
        }
    }

    /// Whether a schedule still has something to fire. Self-healing: a schedule whose
    /// target is gone removes itself, so deleting a playbook or a project folder is all
    /// the user has to do to cancel it.
    private func targetStillExists(for schedule: WorkflowSchedule) -> Bool {
        switch schedule.kind {
        case .playbook:
            let playbookFileURL = playbookStore.fileURL(forSlug: schedule.playbookSlug)
            return FileManager.default.fileExists(atPath: playbookFileURL.path)
        case .project:
            let skillURL = projectsDirectory
                .appendingPathComponent(schedule.playbookSlug)
                .appendingPathComponent("SKILL.md")
            return FileManager.default.fileExists(atPath: skillURL.path)
        }
    }
}

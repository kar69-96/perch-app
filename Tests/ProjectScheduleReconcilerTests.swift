//
//  ProjectScheduleReconcilerTests.swift
//  notch — pure-logic tests
//
//  Two things here are worth real tests because their failures are SILENT.
//
//  The decoder: WorkflowScheduleStore returns [] on any decode error, so a new field that
//  an existing file lacks does not fail loudly — it wipes every schedule the user had.
//
//  The reconciler: it decides what recurs on the user's machine, unattended, indefinitely.
//  Reconciling too eagerly resets fire anchors and turns a five-minute monitor into one
//  that runs every 30 seconds against someone else's server; reconciling too timidly leaves
//  a deleted project checking forever.
//

import Foundation

enum ProjectScheduleReconcilerTests {

    static func run() -> Bool {
        var runner = TestRunner()

        testLegacySchedulesStillDecode(&runner)
        testCadenceParsingMatchesTheSidecar(&runner)
        testDeclarationsNeedBothACadenceAndACommand(&runner)
        testReconcileAddsRemovesAndLeavesStableRowsAlone(&runner)
        testProjectSchedulesFireOnAnInterval(&runner)
        testACorruptIntervalDegradesToSlowNotToAHotLoop(&runner)

        return runner.report(suite: "ProjectScheduleReconciler")
    }

    // MARK: - The upgrade path

    private static func testLegacySchedulesStillDecode(_ runner: inout TestRunner) {
        // A schedules file written before scheduled projects existed: no `kind`, no
        // `intervalMinutes`. It MUST still read, or upgrading Perch silently deletes every
        // repeat the user set up. (Swift's synthesized Decodable throws keyNotFound for a
        // missing key even when the property has a default — hence the explicit decoder.)
        let legacyJSON = """
        [{
          "id": "5E7A0F1C-1111-4222-8333-444444444444",
          "playbookSlug": "morning-standup",
          "playbookTitle": "Morning standup",
          "frequency": "daily",
          "minute": 0,
          "hourOfDay": 9,
          "createdAt": "2026-01-05T09:00:00Z"
        }]
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try? decoder.decode([WorkflowSchedule].self, from: legacyJSON)

        runner.expect(decoded?.count, 1, "a pre-projects schedule still decodes")
        runner.expect(decoded?.first?.kind, .playbook, "an untagged schedule is a playbook")
        runner.expect(decoded?.first?.intervalMinutes, nil, "and carries no interval")
    }

    // MARK: - Cadence

    private static func testCadenceParsingMatchesTheSidecar(_ runner: inout TestRunner) {
        // Both sides parse `every:` because either may read a hand-edited SKILL.md. If they
        // disagreed, Perch would schedule a project the sidecar then refuses to run.
        let parse = ProjectScheduleReconciler.intervalMinutes(fromCadence:)

        runner.expect(parse("5m"), 5, "5m")
        runner.expect(parse("30m"), 30, "30m")
        runner.expect(parse("2h"), 120, "2h")
        runner.expect(parse("1d"), 1440, "1d")
        runner.expect(parse("30"), 30, "a bare number means minutes")
        runner.expect(parse("15 minutes"), 15, "a spelled-out unit")
        runner.expect(parse("1m"), 5, "too fast is clamped, not rejected")
        runner.expect(parse("365d"), 7 * 24 * 60, "absurdly slow is clamped to a week")
        runner.expect(parse("sometimes"), nil, "unusable cadence does not recur")
        runner.expect(parse(""), nil, "empty cadence does not recur")
        runner.expect(parse("0m"), nil, "zero does not recur")
    }

    // MARK: - Declarations

    private static func testDeclarationsNeedBothACadenceAndACommand(_ runner: inout TestRunner) {
        let projects = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: projects) }

        writeProject(in: projects, slug: "ticket-watch", run: "python3 check.py", every: "5m")
        writeProject(in: projects, slug: "csv-convert", run: "python3 convert.py", every: nil)
        // A cadence with nothing to run would fire forever and do nothing.
        writeProject(in: projects, slug: "empty-watch", run: "", every: "5m")
        writeProject(in: projects, slug: "typo-watch", run: "python3 x.py", every: "sometimes")

        let declared = ProjectScheduleReconciler.declarations(inProjectsDirectory: projects)

        runner.expect(declared.count, 1, "only the real monitor is schedulable")
        runner.expect(declared.first?.slug, "ticket-watch", "and it is the right one")
        runner.expect(declared.first?.intervalMinutes, 5, "with its declared cadence")
    }

    // MARK: - Reconciliation

    private static func testReconcileAddsRemovesAndLeavesStableRowsAlone(_ runner: inout TestRunner) {
        let projects = makeTemporaryDirectory()
        let storeDirectory = makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: projects)
            try? FileManager.default.removeItem(at: storeDirectory)
        }
        let store = WorkflowScheduleStore(
            storageFileURL: storeDirectory.appendingPathComponent("workflow-schedules.json")
        )

        // A playbook schedule the user set up: reconciling projects must never touch it.
        store.add(playbookSchedule(slug: "morning-standup"))

        writeProject(in: projects, slug: "ticket-watch", run: "python3 check.py", every: "5m")
        ProjectScheduleReconciler.reconcile(store: store, projectsDirectory: projects)

        runner.expect(store.schedules.count, 2, "the new monitor is registered")
        runner.expectTrue(
            store.schedules.contains { $0.kind == .playbook },
            "the user's playbook schedule is untouched"
        )

        // A second pass with nothing changed must be a NO-OP. Rewriting the row would reset
        // lastFiredAt, and a five-minute monitor would then fire on every 30-second tick.
        let firedAt = Date(timeIntervalSince1970: 1_800_000_000)
        if let project = store.schedules.first(where: { $0.kind == .project }) {
            store.markFired(scheduleId: project.id, at: firedAt)
        }
        let changed = ProjectScheduleReconciler.reconcile(store: store, projectsDirectory: projects)

        runner.expectFalse(changed, "an unchanged declaration writes nothing")
        runner.expect(
            store.schedules.first(where: { $0.kind == .project })?.lastFiredAt,
            firedAt,
            "so the fire anchor survives"
        )

        // Cadence changed in SKILL.md -> the row is replaced with a fresh anchor.
        writeProject(in: projects, slug: "ticket-watch", run: "python3 check.py", every: "1h")
        ProjectScheduleReconciler.reconcile(store: store, projectsDirectory: projects)

        runner.expect(
            store.schedules.first(where: { $0.kind == .project })?.intervalMinutes,
            60,
            "a changed cadence is picked up"
        )
        runner.expect(
            store.schedules.first(where: { $0.kind == .project })?.lastFiredAt,
            nil,
            "and gets a fresh anchor"
        )

        // Deleting the project folder cancels the monitor -- no separate unregister step.
        try? FileManager.default.removeItem(at: projects.appendingPathComponent("ticket-watch"))
        ProjectScheduleReconciler.reconcile(store: store, projectsDirectory: projects)

        runner.expectFalse(
            store.schedules.contains { $0.kind == .project },
            "a deleted project stops recurring"
        )
        runner.expect(store.schedules.count, 1, "and the playbook schedule still survives")
    }

    // MARK: - Firing

    private static func testProjectSchedulesFireOnAnInterval(_ runner: inout TestRunner) {
        // The three original frequencies match CALENDAR COMPONENTS, whose finest unit is
        // hourly. "Every 5 minutes" cannot be expressed that way, so .everyMinutes is a
        // plain offset from the anchor.
        let anchor = Date(timeIntervalSince1970: 1_800_000_000)
        let schedule = projectSchedule(slug: "ticket-watch", intervalMinutes: 5, createdAt: anchor)

        runner.expect(
            schedule.nextFireDate(after: anchor),
            anchor.addingTimeInterval(300),
            "an interval schedule fires one interval after its anchor"
        )
        runner.expect(
            schedule.humanReadableDescription,
            "every 5 minutes",
            "and reads as English"
        )
        runner.expect(
            projectSchedule(slug: "x", intervalMinutes: 120, createdAt: anchor)
                .humanReadableDescription,
            "every 2 hours",
            "hours collapse"
        )
        runner.expect(
            projectSchedule(slug: "x", intervalMinutes: 1440, createdAt: anchor)
                .humanReadableDescription,
            "every day",
            "a day reads as a day"
        )
    }

    private static func testACorruptIntervalDegradesToSlowNotToAHotLoop(_ runner: inout TestRunner) {
        // A hand-edited or half-written row must fail SAFE. Firing every tick against
        // someone else's server is the one outcome that is worse than not firing.
        let anchor = Date(timeIntervalSince1970: 1_800_000_000)
        let corrupt = WorkflowSchedule(
            id: UUID(),
            playbookSlug: "ticket-watch",
            playbookTitle: "Ticket watch",
            frequency: .everyMinutes,
            minute: 0,
            hourOfDay: 0,
            weekday: nil,
            createdAt: anchor,
            lastFiredAt: nil,
            kind: .project,
            intervalMinutes: nil
        )

        runner.expect(
            corrupt.nextFireDate(after: anchor),
            anchor.addingTimeInterval(3600),
            "a missing interval falls back to an hour"
        )
    }

    // MARK: - Helpers

    private static func makeTemporaryDirectory() -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("perch-schedule-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        return directory
    }

    private static func writeProject(in projects: URL, slug: String, run: String, every: String?) {
        let projectDirectory = projects.appendingPathComponent(slug)
        try? FileManager.default.createDirectory(
            at: projectDirectory, withIntermediateDirectories: true
        )
        var frontmatter = "---\nname: \(slug)\nwhen: do the thing\nrun: \(run)\n"
        if let every { frontmatter += "every: \(every)\n" }
        frontmatter += "---\nThe body.\n"
        try? frontmatter.write(
            to: projectDirectory.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
    }

    private static func playbookSchedule(slug: String) -> WorkflowSchedule {
        WorkflowSchedule(
            id: UUID(),
            playbookSlug: slug,
            playbookTitle: slug,
            frequency: .daily,
            minute: 0,
            hourOfDay: 9,
            weekday: nil,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastFiredAt: nil,
            kind: .playbook,
            intervalMinutes: nil
        )
    }

    private static func projectSchedule(
        slug: String, intervalMinutes: Int, createdAt: Date
    ) -> WorkflowSchedule {
        WorkflowSchedule(
            id: UUID(),
            playbookSlug: slug,
            playbookTitle: slug,
            frequency: .everyMinutes,
            minute: 0,
            hourOfDay: 0,
            weekday: nil,
            createdAt: createdAt,
            lastFiredAt: nil,
            kind: .project,
            intervalMinutes: intervalMinutes
        )
    }
}

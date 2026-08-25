//
//  ProjectScheduleReconciler.swift
//  Perch
//
//  Keeps the schedule store in step with what the projects on disk actually declare.
//
//  A project the agent built can carry `every: 5m` in its SKILL.md, which means "keep
//  running my `run:` command on this cadence". Something has to turn that line into a row
//  the scheduler fires, and the obvious design — have the sidecar register a schedule over
//  RPC when it finishes a build — is the wrong one, for three reasons:
//
//    1. Two writers, one file. WorkflowScheduleStore rewrites the whole array on every
//       markFired, so a sidecar writing it concurrently would lose rows to a lost update.
//    2. Sidecar→app notifications are FIRE AND FORGET: JsonRpcServer.emit silently drops
//       events when no client is attached. A registration that vanishes leaves the user
//       with a monitor they were told exists and which never runs.
//    3. It would drift. Registration happens once; the SKILL.md is edited, rebuilt, and
//       deleted afterwards.
//
//  So there is no registration at all. SKILL.md is the source of truth, the app is the only
//  writer, and this reconciles one to the other — the same self-healing shape
//  WorkflowScheduler already uses when it drops a schedule whose playbook file is gone.
//  Anything true on disk becomes true in the store on the next pass, whatever happened.
//
//  Pure Foundation (no AppKit, no Combine) so scripts/run-swift-tests.sh can compile and
//  exercise it directly.
//

import Foundation

/// One project's scheduling intent, as declared in its SKILL.md frontmatter.
struct ProjectScheduleDeclaration: Equatable {
    let slug: String
    let title: String
    let intervalMinutes: Int

    /// Matches the sidecar's clamp (`builder/schedule.py`). Both sides enforce it because
    /// either could be the one reading a hand-edited SKILL.md, and a five-second cadence
    /// would hammer someone else's server 720 times an hour.
    static let minimumIntervalMinutes = 5
    static let maximumIntervalMinutes = 7 * 24 * 60
}

enum ProjectScheduleReconciler {

    /// Reads every `<projects>/<slug>/SKILL.md` and returns those declaring a usable
    /// cadence AND a command to run. A cadence with no `run:` is dropped deliberately: it
    /// would produce a schedule that fires forever and does nothing.
    static func declarations(inProjectsDirectory projectsDirectory: URL) -> [ProjectScheduleDeclaration] {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: projectsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return entries.compactMap { entry -> ProjectScheduleDeclaration? in
            let skillURL = entry.appendingPathComponent("SKILL.md")
            guard let text = try? String(contentsOf: skillURL, encoding: .utf8) else { return nil }
            let fields = parseFrontmatter(text)
            guard let cadence = fields["every"],
                  let minutes = intervalMinutes(fromCadence: cadence),
                  let runCommand = fields["run"],
                  !runCommand.trimmingCharacters(in: .whitespaces).isEmpty
            else {
                return nil
            }
            let slug = entry.lastPathComponent
            return ProjectScheduleDeclaration(
                slug: slug,
                title: fields["name"] ?? slug,
                intervalMinutes: minutes
            )
        }
        .sorted { $0.slug < $1.slug }
    }

    /// Applies the declarations to the store: adds what is new, drops what is gone,
    /// re-adds what changed cadence. Returns true when anything was written.
    ///
    /// An UNCHANGED schedule is left completely alone — that is what preserves its
    /// `lastFiredAt`. Rewriting rows every pass would reset the anchor and a five-minute
    /// monitor would fire on every 30-second tick instead.
    @discardableResult
    static func reconcile(
        store: WorkflowScheduleStore,
        projectsDirectory: URL,
        now: Date = Date()
    ) -> Bool {
        let declared = declarations(inProjectsDirectory: projectsDirectory)
        let declaredBySlug = Dictionary(uniqueKeysWithValues: declared.map { ($0.slug, $0) })
        let existingProjectSchedules = store.schedules.filter { $0.kind == .project }
        var didChange = false

        for schedule in existingProjectSchedules {
            let declaration = declaredBySlug[schedule.playbookSlug]
            // Gone from disk, or its cadence changed: drop the row. A cadence change is a
            // remove+add rather than an edit because the store has no update operation,
            // and a new cadence deserves a fresh anchor anyway.
            if declaration == nil || declaration?.intervalMinutes != schedule.intervalMinutes {
                store.remove(scheduleId: schedule.id)
                didChange = true
            }
        }

        let liveSlugs = Set(
            store.schedules
                .filter { $0.kind == .project }
                .map(\.playbookSlug)
        )
        for declaration in declared where !liveSlugs.contains(declaration.slug) {
            store.add(
                WorkflowSchedule(
                    id: UUID(),
                    playbookSlug: declaration.slug,
                    playbookTitle: declaration.title,
                    frequency: .everyMinutes,
                    minute: 0,
                    hourOfDay: 0,
                    weekday: nil,
                    createdAt: now,
                    // Never fired yet. Due-ness anchors on createdAt, so a newly built
                    // monitor waits one full interval before its first check rather than
                    // firing the instant it is registered.
                    lastFiredAt: nil,
                    kind: .project,
                    intervalMinutes: declaration.intervalMinutes
                )
            )
            didChange = true
        }
        return didChange
    }

    // MARK: - Frontmatter

    /// The `---\nkey: value\n---` header, parsed exactly as the sidecar parses it
    /// (`project_store._parse_skill_file`): line-oriented, first colon splits, no YAML.
    /// The two must not disagree — if this accepted something the sidecar rejects, Perch
    /// would schedule a project the sidecar then refuses to run.
    static func parseFrontmatter(_ text: String) -> [String: String] {
        let lines = text.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return [:] }

        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" { break }
            guard let separatorIndex = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[trimmed.startIndex..<separatorIndex])
                .trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: separatorIndex)...])
                .trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { fields[key] = value }
        }
        return fields
    }

    /// `"5m"` → 5, `"2h"` → 120, `"1d"` → 1440. Mirrors `builder/schedule.py`, including
    /// its clamp and its bare-number-means-minutes rule. Returns nil for anything unusable,
    /// so a typo leaves the project hand-runnable instead of recurring wrongly.
    static func intervalMinutes(fromCadence rawCadence: String) -> Int? {
        let cadence = rawCadence.trimmingCharacters(in: .whitespaces).lowercased()
        guard !cadence.isEmpty else { return nil }

        let digits = cadence.prefix { $0.isNumber }
        guard !digits.isEmpty, let amount = Int(digits), amount > 0 else { return nil }

        let unit = cadence.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        let multiplier: Int
        switch true {
        case unit.isEmpty, unit.hasPrefix("m"): multiplier = 1
        case unit.hasPrefix("h"): multiplier = 60
        case unit.hasPrefix("d"): multiplier = 1440
        default: return nil
        }

        let minutes = amount * multiplier
        return min(
            max(minutes, ProjectScheduleDeclaration.minimumIntervalMinutes),
            ProjectScheduleDeclaration.maximumIntervalMinutes
        )
    }
}

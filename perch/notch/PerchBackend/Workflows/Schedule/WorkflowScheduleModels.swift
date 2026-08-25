//
//  WorkflowScheduleModels.swift
//  Perch
//
//  Pure value types for "Repeat this": a saved schedule that re-runs a
//  persisted workflow playbook on a time-based trigger (hourly / daily /
//  weekly). The only non-trivial logic is `nextFireDate(after:)`, which
//  delegates to Calendar so DST and month boundaries are handled correctly.
//
//  Pure (Foundation only) so the CLI harness (scripts/check-workflow-share.sh)
//  can compile and exercise the real scheduling math.
//

import Foundation

enum WorkflowScheduleFrequency: String, Codable, CaseIterable {
    case hourly
    case daily
    case weekly
    /// A fixed interval in minutes, carried in `intervalMinutes`. The three cases above
    /// match CALENDAR COMPONENTS (":15 past every hour"), whose finest granularity is
    /// hourly — fine for "repeat this workflow", useless for "check this page every five
    /// minutes". Scheduled projects need the latter, so they get a real interval instead.
    case everyMinutes
}

/// What a schedule fires. Playbooks are the original screen-demonstration lane (an in-app
/// CGEvent agent); projects are model-written code the sidecar runs in a sandbox. They
/// share the timing/anchoring logic here and diverge only at dispatch, which is why this
/// is a discriminator on one type rather than two parallel schedulers.
enum WorkflowScheduleKind: String, Codable {
    case playbook
    case project
}

/// One saved repeat-trigger for a playbook. Immutable — `markingFired(at:)`
/// returns an updated copy instead of mutating.
struct WorkflowSchedule: Codable, Identifiable, Equatable {
    let id: UUID
    /// The playbook this schedule re-runs, by its on-disk slug.
    let playbookSlug: String
    /// The playbook's title, denormalized for display without a disk read.
    let playbookTitle: String
    let frequency: WorkflowScheduleFrequency
    /// Minute past the hour (hourly) or minute of `hourOfDay` (daily/weekly).
    let minute: Int
    /// 0–23. Ignored for hourly schedules.
    let hourOfDay: Int
    /// Calendar weekday units, 1 (Sunday) – 7 (Saturday). Weekly only.
    let weekday: Int?
    let createdAt: Date
    /// When the scheduler last started a run for this schedule. Due-ness is
    /// computed from this anchor, so a machine asleep through several slots
    /// fires exactly once on wake (no backfill loop).
    let lastFiredAt: Date?

    // Both added AFTER this type shipped. The store returns [] on ANY decode failure
    // (WorkflowScheduleStore.decode), so a new key that an existing file lacks would not
    // fail loudly -- it would silently wipe every schedule the user had.
    //
    // A default value is NOT enough to prevent that: Swift's synthesized Decodable throws
    // keyNotFound for a missing key even when the property has a default (measured, not
    // assumed). Hence the explicit init(from:) below, in an EXTENSION so the memberwise
    // initializer survives. Any future field added here must be decoded the same way.

    /// Playbook (the default, and every schedule written before projects existed) or
    /// project. Decoded leniently so an older file still reads as a playbook schedule.
    var kind: WorkflowScheduleKind = .playbook
    /// The interval for `.everyMinutes`. Ignored by the calendar-matched frequencies.
    var intervalMinutes: Int?

    /// The next instant this schedule should fire, strictly after
    /// `referenceDate`.
    func nextFireDate(after referenceDate: Date, calendar: Calendar = .current) -> Date {
        var matchingComponents = DateComponents()
        switch frequency {
        case .everyMinutes:
            // A plain offset from the anchor, NOT a calendar match: "every 5 minutes" has
            // no component pattern to match against. Falls back to an hour if the interval
            // is missing or nonsensical, so a corrupt row degrades to slow rather than to
            // a hot loop against someone else's server.
            let minutes = max(1, intervalMinutes ?? 60)
            return referenceDate.addingTimeInterval(TimeInterval(minutes) * 60)
        case .hourly:
            matchingComponents.minute = minute
        case .daily:
            matchingComponents.hour = hourOfDay
            matchingComponents.minute = minute
        case .weekly:
            // Default to Monday if a weekly schedule somehow lost its weekday.
            matchingComponents.weekday = weekday ?? 2
            matchingComponents.hour = hourOfDay
            matchingComponents.minute = minute
        }
        return calendar.nextDate(
            after: referenceDate,
            matching: matchingComponents,
            matchingPolicy: .nextTime
        ) ?? referenceDate.addingTimeInterval(3600)
    }

    /// A copy with `lastFiredAt` advanced to `firedAt`.
    func markingFired(at firedAt: Date) -> WorkflowSchedule {
        WorkflowSchedule(
            id: id,
            playbookSlug: playbookSlug,
            playbookTitle: playbookTitle,
            frequency: frequency,
            minute: minute,
            hourOfDay: hourOfDay,
            weekday: weekday,
            createdAt: createdAt,
            lastFiredAt: firedAt,
            kind: kind,
            intervalMinutes: intervalMinutes
        )
    }

    /// "every hour at :15" / "every day at 9:00 AM" / "every Monday at 9:00 AM"
    /// — shown in the schedule surface's confirmation line.
    var humanReadableDescription: String {
        switch frequency {
        case .everyMinutes:
            let minutes = intervalMinutes ?? 60
            if minutes % 1440 == 0 {
                let days = minutes / 1440
                return days == 1 ? "every day" : "every \(days) days"
            }
            if minutes % 60 == 0 {
                let hours = minutes / 60
                return hours == 1 ? "every hour" : "every \(hours) hours"
            }
            return "every \(minutes) minutes"
        case .hourly:
            return String(format: "every hour at :%02d", minute)
        case .daily:
            return "every day at \(formattedTimeOfDay)"
        case .weekly:
            return "every \(weekdayName) at \(formattedTimeOfDay)"
        }
    }

    private var formattedTimeOfDay: String {
        let isMorning = hourOfDay < 12
        var displayHour = hourOfDay % 12
        if displayHour == 0 { displayHour = 12 }
        return String(format: "%d:%02d %@", displayHour, minute, isMorning ? "AM" : "PM")
    }

    private var weekdayName: String {
        let weekdayNames = [
            "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
        ]
        let weekdayIndex = (weekday ?? 2) - 1
        guard weekdayNames.indices.contains(weekdayIndex) else { return "Monday" }
        return weekdayNames[weekdayIndex]
    }
}

// MARK: - Backward-compatible decoding

extension WorkflowSchedule {
    /// Decodes a schedule written by ANY version of Perch.
    ///
    /// `kind` and `intervalMinutes` did not exist when this file format shipped, and the
    /// store treats a decode error as "no schedules at all" — so a file missing them must
    /// read cleanly rather than throw. A row with no `kind` is a playbook schedule, which
    /// is what every pre-existing row is.
    ///
    /// In an extension on purpose: declaring `init(from:)` in the struct body would remove
    /// the synthesized memberwise initializer that the rest of the app builds these with.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            playbookSlug: try container.decode(String.self, forKey: .playbookSlug),
            playbookTitle: try container.decode(String.self, forKey: .playbookTitle),
            frequency: try container.decode(WorkflowScheduleFrequency.self, forKey: .frequency),
            minute: try container.decode(Int.self, forKey: .minute),
            hourOfDay: try container.decode(Int.self, forKey: .hourOfDay),
            weekday: try container.decodeIfPresent(Int.self, forKey: .weekday),
            createdAt: try container.decode(Date.self, forKey: .createdAt),
            lastFiredAt: try container.decodeIfPresent(Date.self, forKey: .lastFiredAt),
            kind: try container.decodeIfPresent(WorkflowScheduleKind.self, forKey: .kind)
                ?? .playbook,
            intervalMinutes: try container.decodeIfPresent(Int.self, forKey: .intervalMinutes)
        )
    }
}

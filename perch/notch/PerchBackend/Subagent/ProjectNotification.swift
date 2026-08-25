//
//  ProjectNotification.swift
//  Perch
//
//  One thing a built project wants to tell the user — usually the answer a monitor was
//  built to deliver ("the Go Wild pass is available"), sometimes that the monitor itself
//  broke.
//
//  This exists as its own type because of what it is NOT. Every other message the sidecar
//  sends belongs to a run: it carries a subagentId, and the app routes it to that run's
//  card. A scheduled project has no run — it is code the user is not watching, executing
//  on a timer, possibly days after they asked for it. So it needs a delivery path that
//  does not begin by looking up a run, or it would be dropped silently.
//
//  Which is the whole point. The failure this feature was built to end is a background job
//  whose result never surfaces: a user relying on a monitor that has been quietly erroring
//  for a week is worse off than one with no monitor at all, because they are trusting a
//  silence that means nothing.
//

import Foundation

struct ProjectNotification: Equatable {
    /// What to tell the user, already capped to one notch-sized line by the sidecar.
    let message: String
    /// Which project said it, so the user knows what is talking to them.
    let projectSlug: String
    /// Optional short heading; empty when the project did not set one.
    let title: String
    /// True when this is "your scheduled job broke" rather than a real finding.
    let isFailure: Bool

    /// The line actually spoken/shown. A finding speaks for itself; a failure has to name
    /// the project, or "couldn't run its scheduled check" is unattributable.
    var spokenLine: String {
        if isFailure { return message }
        return title.isEmpty ? message : "\(title): \(message)"
    }
}

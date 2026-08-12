//
//  SpotifyAdMutePolicy.swift
//  notch
//
//  The mute/unmute state machine, as a pure function of (state, observation).
//
//  Keeping it pure is what makes the failure modes testable: a stuck mute is
//  the only truly unacceptable outcome of this feature, and the guards against
//  it (user override, timeout, unreadable probe) are all decided here.
//

import Foundation

struct SpotifyAdMutePolicy {

    /// Longest we will ever hold a mute before force-restoring, in case the
    /// "ad ended" signal never arrives (missed notification, Spotify paused
    /// mid-ad, machine slept).
    let maxMuteDuration: TimeInterval

    /// What we set Spotify to during an ad. A whisper rather than a hard zero,
    /// so the ad keeps playing to its end and the break actually clears —
    /// silence risks Spotify sitting on the ad instead of advancing past it.
    ///
    /// It is also the level a later poll reads back, which is why the
    /// user-override check compares against THIS and not against zero.
    let mutedVolume: Int

    init(maxMuteDuration: TimeInterval = 60, mutedVolume: Int = 1) {
        self.maxMuteDuration = maxMuteDuration
        self.mutedVolume = mutedVolume
    }

    enum State: Equatable {
        case idle
        /// We silenced Spotify and owe the user `restoreVolume` back. `since` is
        /// when the CURRENT ad started, not when the break did — see `decide`.
        case muted(restoreVolume: Int, since: Date, adIdentity: String?)
    }

    struct Observation: Equatable {
        let isAd: Bool
        /// Spotify's app volume, 0...100. Negative means the probe failed.
        let volume: Int
        /// The ad's track id, so consecutive ads in one break can be told apart.
        /// Nil when there is no ad or the id couldn't be read.
        let adIdentity: String?
        let now: Date
    }

    enum Action: Equatable {
        case none
        case mute(restoring: Int)
        case restore(volume: Int)
    }

    struct Decision: Equatable {
        let action: Action
        let state: State
    }

    func decide(state: State, observation: Observation) -> Decision {
        // An unreadable volume tells us nothing. Never act on it: don't mute
        // without a value to give back, and don't abandon a pending restore
        // just because one probe failed — the timeout is the backstop.
        guard observation.volume >= 0 else {
            return Decision(action: .none, state: state)
        }

        switch state {
        case .idle:
            // Nothing to do unless an ad is playing over sound louder than our
            // own muted level. Below that there is nothing to reduce, our mute
            // would be indistinguishable from the user's own setting, and we
            // could never "restore" them to something louder than they left it.
            guard observation.isAd, observation.volume > mutedVolume else {
                return Decision(action: .none, state: .idle)
            }
            return Decision(
                action: .mute(restoring: observation.volume),
                state: .muted(
                    restoreVolume: observation.volume,
                    since: observation.now,
                    adIdentity: observation.adIdentity
                )
            )

        case let .muted(restoreVolume, since, adIdentity):
            // The volume is no longer where we left it — only the user could
            // have done that. Let go rather than stomping their choice later.
            // Compared against `mutedVolume`, NOT zero: reading back our own
            // mute must not look like interference, or we would abandon every
            // mute on the very next poll and never restore.
            if observation.volume != mutedVolume {
                return Decision(action: .none, state: .idle)
            }

            // Spotify plays two or three ads back to back. A new ad id means the
            // break is still running normally, so the clock restarts and the cap
            // measures THIS ad — a cap spanning the whole break would hand the
            // volume back mid-ad, which is the one thing this must never do.
            // Without an id there is nothing to compare, and the clock has to
            // keep running or the fail-safe could never fire at all.
            if observation.isAd,
               let currentAdIdentity = observation.adIdentity,
               currentAdIdentity != adIdentity {
                return Decision(
                    action: .none,
                    state: .muted(
                        restoreVolume: restoreVolume,
                        since: observation.now,
                        adIdentity: currentAdIdentity
                    )
                )
            }

            let heldTooLong = observation.now.timeIntervalSince(since) > maxMuteDuration
            if heldTooLong || !observation.isAd {
                return Decision(action: .restore(volume: restoreVolume), state: .idle)
            }

            return Decision(action: .none, state: state)
        }
    }
}

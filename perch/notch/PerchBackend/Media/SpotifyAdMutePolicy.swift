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

    init(maxMuteDuration: TimeInterval = 60) {
        self.maxMuteDuration = maxMuteDuration
    }

    enum State: Equatable {
        case idle
        /// We silenced Spotify and owe the user `restoreVolume` back.
        case muted(restoreVolume: Int, since: Date)
    }

    struct Observation: Equatable {
        let isAd: Bool
        /// Spotify's app volume, 0...100. Negative means the probe failed.
        let volume: Int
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
            // Nothing to do unless an ad is playing over audible sound. If the
            // user is already at zero we never take ownership, so we can never
            // "restore" them to something louder than they left it.
            guard observation.isAd, observation.volume > 0 else {
                return Decision(action: .none, state: .idle)
            }
            return Decision(
                action: .mute(restoring: observation.volume),
                state: .muted(restoreVolume: observation.volume, since: observation.now)
            )

        case let .muted(restoreVolume, since):
            // The volume moved while we held it at zero — only the user could
            // have done that. Let go rather than stomping their choice later.
            if observation.volume != 0 {
                return Decision(action: .none, state: .idle)
            }

            let heldTooLong = observation.now.timeIntervalSince(since) > maxMuteDuration
            if heldTooLong || !observation.isAd {
                return Decision(action: .restore(volume: restoreVolume), state: .idle)
            }

            return Decision(action: .none, state: state)
        }
    }
}

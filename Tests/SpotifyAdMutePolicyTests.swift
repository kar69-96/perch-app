//
//  SpotifyAdMutePolicyTests.swift
//  notch — pure-logic tests
//
//  The failure modes matter more than the happy path here: leaving somebody
//  silently muted is the one outcome this feature must never produce.
//

import Foundation

enum SpotifyAdMutePolicyTests {

    private static let t0 = Date(timeIntervalSince1970: 1_000_000)
    private static let policy = SpotifyAdMutePolicy(maxMuteDuration: 60)

    private static func observe(ad: Bool, volume: Int, at offset: TimeInterval = 0) -> SpotifyAdMutePolicy.Observation {
        .init(isAd: ad, volume: volume, now: t0.addingTimeInterval(offset))
    }

    static func run() -> Bool {
        var t = TestRunner()

        // MARK: Happy path

        let adStarts = policy.decide(state: .idle, observation: observe(ad: true, volume: 70))
        t.expect(adStarts.action, .mute(restoring: 70), "an ad while idle mutes and remembers the volume")
        t.expect(adStarts.state, .muted(restoreVolume: 70, since: t0), "muting records when it started")

        let adContinues = policy.decide(
            state: .muted(restoreVolume: 70, since: t0),
            observation: observe(ad: true, volume: 0, at: 10)
        )
        t.expect(adContinues.action, .none, "a second poll during the same ad does nothing")
        t.expect(adContinues.state, .muted(restoreVolume: 70, since: t0), "the mute start time doesn't drift")

        let adEnds = policy.decide(
            state: .muted(restoreVolume: 70, since: t0),
            observation: observe(ad: false, volume: 0, at: 30)
        )
        t.expect(adEnds.action, .restore(volume: 70), "music returning restores the exact prior volume")
        t.expect(adEnds.state, .idle, "restoring returns to idle")

        // MARK: Never touch a volume we don't own

        let alreadySilent = policy.decide(state: .idle, observation: observe(ad: true, volume: 0))
        t.expect(alreadySilent.action, .none, "an ad while already at zero is left alone")
        t.expect(alreadySilent.state, .idle, "…and never becomes ours to restore, so it can't get louder later")

        let userOverrode = policy.decide(
            state: .muted(restoreVolume: 70, since: t0),
            observation: observe(ad: true, volume: 40, at: 5)
        )
        t.expect(userOverrode.action, .none, "if the volume moved during the ad, the user took over")
        t.expect(userOverrode.state, .idle, "…so we let go rather than stomping their choice at the end")

        let noMusicNoAd = policy.decide(state: .idle, observation: observe(ad: false, volume: 70))
        t.expect(noMusicNoAd.action, .none, "ordinary music is untouched")

        // MARK: Fail-safes — a stuck mute must always end

        let timedOut = policy.decide(
            state: .muted(restoreVolume: 70, since: t0),
            observation: observe(ad: true, volume: 0, at: 61)
        )
        t.expect(timedOut.action, .restore(volume: 70), "a mute that outlives any plausible ad force-restores")
        t.expect(timedOut.state, .idle, "…and gives up ownership")

        let atTheLimit = policy.decide(
            state: .muted(restoreVolume: 70, since: t0),
            observation: observe(ad: true, volume: 0, at: 60)
        )
        t.expect(atTheLimit.action, .none, "the timeout is exclusive — exactly at the limit is still fine")

        // MARK: Unreadable volume

        let unreadableIdle = policy.decide(state: .idle, observation: observe(ad: true, volume: -1))
        t.expect(unreadableIdle.action, .none, "we never mute without knowing what to restore")
        t.expect(unreadableIdle.state, .idle, "an unreadable probe changes nothing")

        let unreadableMuted = policy.decide(
            state: .muted(restoreVolume: 70, since: t0),
            observation: observe(ad: false, volume: -1, at: 5)
        )
        t.expect(unreadableMuted.action, .none, "an unreadable probe while muted waits…")
        t.expect(unreadableMuted.state, .muted(restoreVolume: 70, since: t0), "…keeping the pending restore, which the timeout will settle")

        // MARK: Restoring a volume of zero is a no-op, not a mute we forgot

        let mutedFromZeroIsImpossible = policy.decide(state: .idle, observation: observe(ad: true, volume: 1))
        t.expect(mutedFromZeroIsImpossible.action, .mute(restoring: 1), "even volume 1 is worth preserving")

        return t.report(suite: "SpotifyAdMutePolicy")
    }
}

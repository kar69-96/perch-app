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
    private static let policy = SpotifyAdMutePolicy(maxMuteDuration: 60, mutedVolume: 1)
    /// What Spotify's volume reads while WE hold it down. Not zero: a whisper
    /// keeps the ad playing through to its end, where a hard zero risks Spotify
    /// simply not advancing.
    private static let mutedLevel = 1

    private static func observe(
        ad: Bool,
        volume: Int,
        at offset: TimeInterval = 0,
        adIdentity: String? = "spotify:ad:first"
    ) -> SpotifyAdMutePolicy.Observation {
        .init(
            isAd: ad,
            volume: volume,
            adIdentity: ad ? adIdentity : nil,
            now: t0.addingTimeInterval(offset)
        )
    }

    private static func muted(
        restoreVolume: Int = 70,
        since offset: TimeInterval = 0,
        adIdentity: String? = "spotify:ad:first"
    ) -> SpotifyAdMutePolicy.State {
        .muted(restoreVolume: restoreVolume, since: t0.addingTimeInterval(offset), adIdentity: adIdentity)
    }

    static func run() -> Bool {
        var t = TestRunner()

        // MARK: Happy path

        let adStarts = policy.decide(state: .idle, observation: observe(ad: true, volume: 70))
        t.expect(adStarts.action, .mute(restoring: 70), "an ad while idle mutes and remembers the volume")
        t.expect(adStarts.state, muted(), "muting records when it started and which ad it is")

        let adContinues = policy.decide(
            state: muted(),
            observation: observe(ad: true, volume: mutedLevel, at: 10)
        )
        t.expect(adContinues.action, .none, "a second poll during the same ad does nothing")
        t.expect(adContinues.state, muted(), "the mute start time doesn't drift")

        let adEnds = policy.decide(
            state: muted(),
            observation: observe(ad: false, volume: mutedLevel, at: 30)
        )
        t.expect(adEnds.action, .restore(volume: 70), "music returning restores the exact prior volume")
        t.expect(adEnds.state, .idle, "restoring returns to idle")

        // MARK: Never touch a volume we don't own

        let alreadySilent = policy.decide(state: .idle, observation: observe(ad: true, volume: 0))
        t.expect(alreadySilent.action, .none, "an ad while already at zero is left alone")
        t.expect(alreadySilent.state, .idle, "…and never becomes ours to restore, so it can't get louder later")

        let userOverrode = policy.decide(
            state: muted(),
            observation: observe(ad: true, volume: 40, at: 5)
        )
        t.expect(userOverrode.action, .none, "if the volume moved during the ad, the user took over")
        t.expect(userOverrode.state, .idle, "…so we let go rather than stomping their choice at the end")

        let noMusicNoAd = policy.decide(state: .idle, observation: observe(ad: false, volume: 70))
        t.expect(noMusicNoAd.action, .none, "ordinary music is untouched")

        // MARK: Fail-safes — a stuck mute must always end

        let timedOut = policy.decide(
            state: muted(),
            observation: observe(ad: true, volume: mutedLevel, at: 61)
        )
        t.expect(timedOut.action, .restore(volume: 70), "a mute that outlives any plausible ad force-restores")
        t.expect(timedOut.state, .idle, "…and gives up ownership")

        let atTheLimit = policy.decide(
            state: muted(),
            observation: observe(ad: true, volume: mutedLevel, at: 60)
        )
        t.expect(atTheLimit.action, .none, "the timeout is exclusive — exactly at the limit is still fine")

        // MARK: The timeout measures ONE ad, not a whole ad break
        //
        // Observed live: a real break un-muted at exactly the 60s cap, mid-break.
        // Spotify plays two or three ads back to back, and a cap spanning the
        // whole break hands the volume back into the middle of an ad — the exact
        // thing this feature exists to prevent. Each new ad restarts the clock.

        let secondAdInTheBreak = policy.decide(
            state: muted(),
            observation: observe(ad: true, volume: mutedLevel, at: 30, adIdentity: "spotify:ad:second")
        )
        t.expect(secondAdInTheBreak.action, .none, "a new ad in the same break keeps the mute")
        t.expect(
            secondAdInTheBreak.state,
            muted(since: 30, adIdentity: "spotify:ad:second"),
            "…and restarts the clock, so the cap measures this ad rather than the break"
        )

        let stillTheSecondAdLater = policy.decide(
            state: muted(since: 30, adIdentity: "spotify:ad:second"),
            observation: observe(ad: true, volume: mutedLevel, at: 61, adIdentity: "spotify:ad:second")
        )
        t.expect(
            stillTheSecondAdLater.action,
            .none,
            "61s into the BREAK but only 31s into this ad — no force-restore, which is the bug the live run exposed"
        )

        let oneAdStuckPastTheCap = policy.decide(
            state: muted(since: 30, adIdentity: "spotify:ad:second"),
            observation: observe(ad: true, volume: mutedLevel, at: 91, adIdentity: "spotify:ad:second")
        )
        t.expect(
            oneAdStuckPastTheCap.action,
            .restore(volume: 70),
            "a SINGLE ad outliving the cap is still stuck — the fail-safe survives"
        )

        let adIdentityUnreadable = policy.decide(
            state: muted(adIdentity: nil),
            observation: observe(ad: true, volume: mutedLevel, at: 10, adIdentity: nil)
        )
        t.expect(
            adIdentityUnreadable.state,
            muted(adIdentity: nil),
            "with no id to compare, the clock must NOT reset — otherwise the fail-safe could never fire"
        )

        // MARK: Unreadable volume

        let unreadableIdle = policy.decide(state: .idle, observation: observe(ad: true, volume: -1))
        t.expect(unreadableIdle.action, .none, "we never mute without knowing what to restore")
        t.expect(unreadableIdle.state, .idle, "an unreadable probe changes nothing")

        let unreadableMuted = policy.decide(
            state: muted(),
            observation: observe(ad: false, volume: -1, at: 5)
        )
        t.expect(unreadableMuted.action, .none, "an unreadable probe while muted waits…")
        t.expect(unreadableMuted.state, muted(), "…keeping the pending restore, which the timeout will settle")

        // MARK: We mute to a whisper, not to zero — so "still muted" reads as
        // `mutedLevel`, and the user-override check must compare against THAT.
        //
        // Comparing against 0 instead would make our own mute look like the user
        // grabbing the slider: the very next poll abandons the mute, the restore
        // never fires, and the volume is left at 1 for good. The whole feature
        // fails silently, which is why this case exists.

        let ourOwnMuteIsNotAnOverride = policy.decide(
            state: muted(),
            observation: observe(ad: true, volume: mutedLevel, at: 2)
        )
        t.expect(ourOwnMuteIsNotAnOverride.action, .none, "reading back our own muted level is not the user interfering")
        t.expect(ourOwnMuteIsNotAnOverride.state, muted(), "…so the mute is still ours to give back")

        let userDraggedToSilence = policy.decide(
            state: muted(),
            observation: observe(ad: true, volume: 0, at: 5)
        )
        t.expect(userDraggedToSilence.action, .none, "a volume that is not our muted level means the user moved it")
        t.expect(userDraggedToSilence.state, .idle, "…even when they moved it DOWN, we let go")

        let alreadyAtTheWhisper = policy.decide(state: .idle, observation: observe(ad: true, volume: mutedLevel))
        t.expect(alreadyAtTheWhisper.action, .none, "an ad while already at the muted level leaves it alone")
        t.expect(alreadyAtTheWhisper.state, .idle, "…since our mute would be indistinguishable from their setting")

        let quietButAudible = policy.decide(state: .idle, observation: observe(ad: true, volume: 2))
        t.expect(quietButAudible.action, .mute(restoring: 2), "anything above the muted level is still worth preserving")

        return t.report(suite: "SpotifyAdMutePolicy")
    }
}

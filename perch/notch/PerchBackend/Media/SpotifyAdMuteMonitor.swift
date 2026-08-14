//
//  SpotifyAdMuteMonitor.swift
//  notch
//
//  Silences Spotify while an ad plays and hands the volume straight back when
//  music returns.
//
//  Three deliberate choices:
//
//  • It mutes SPOTIFY's own volume, never the system output device. A call, a
//    video, or Perch's own voice keeps playing, and it never fights
//    `VolumeManager`, which owns the system device and the notch volume HUD.
//  • It runs independently of `MusicManager`'s selected media source, so it
//    works whether or not the user picked Spotify as Perch's music source.
//  • It never speaks to Spotify unless Spotify is already running and the
//    setting is on — `tell application "Spotify"` would otherwise LAUNCH it,
//    and would ask for Automation permission the user hasn't opted into.
//

import AppKit
import Combine
import Defaults
import Foundation

@MainActor
final class SpotifyAdMuteMonitor: ObservableObject {

    private static let spotifyBundleIdentifier = "com.spotify.client"
    private static let playbackStateChanged = Notification.Name("com.spotify.client.PlaybackStateChanged")

    /// We poll the whole time Spotify is running, not just while muted.
    ///
    /// Spotify's `PlaybackStateChanged` notification is undocumented and, in
    /// practice, does not always arrive — a live session sat through real ads
    /// having probed exactly once, at launch, because nothing ever woke it
    /// again. The notification is now only an optimization for instant
    /// response; the timer is what makes the feature actually work.
    private static let idlePollInterval: TimeInterval = 2.0
    /// Tighter while muted, so the volume comes back promptly when music returns.
    private static let mutedPollInterval: TimeInterval = 1.0

    /// After this many consecutive AppleScript failures we stop probing until the
    /// next start / re-toggle. Almost always means Automation permission was
    /// denied, and retrying forever would just re-prompt.
    private static let maxConsecutiveFailures = 3

    private let policy = SpotifyAdMutePolicy()
    private var state: SpotifyAdMutePolicy.State = .idle

    private var notificationObserver: NSObjectProtocol?
    private var pollTimer: Timer?
    private var pollInterval: TimeInterval?
    /// Last track we wrote a line for, so the log records each track change
    /// once rather than every poll.
    private var lastLoggedTrackIdentity: String?
    private var settingCancellable: AnyCancellable?
    private var probeInFlight = false
    private var consecutiveFailures = 0
    private var isRunning = false
    /// Ads are rare and the mute is silent by design, so without one positive
    /// line there is no way to tell "watching, nothing to do" apart from
    /// "never started". Logged once per session, not per probe.
    private var hasLoggedFirstSuccessfulProbe = false

    // MARK: - Lifecycle

    func start() {
        guard !isRunning else { return }
        isRunning = true

        settingCancellable = Defaults.publisher(.muteSpotifyAds)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] change in
                Task { @MainActor in self?.handleSettingChanged(enabled: change.newValue) }
            }

        // A mute that outlived the last session (quit or crash mid-ad) is given
        // back before anything else — the user should never find Spotify silent.
        restorePendingVolumeFromPreviousSession()

        guard Defaults[.muteSpotifyAds] else { return }
        beginObserving()
    }

    func stop() {
        isRunning = false
        settingCancellable = nil
        endObserving()
        // Called from `applicationWillTerminate`, so this has to finish before the
        // process does — no async hop.
        restoreNowSynchronously()
    }

    private func beginObserving() {
        guard notificationObserver == nil else { return }
        consecutiveFailures = 0
        notificationObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.playbackStateChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.probe() }
        }
        // The timer is the real driver — start it immediately, and keep it
        // running even while Spotify is closed (the probe cheaply skips), so the
        // feature revives on its own when Spotify comes back.
        startPolling(every: Self.idlePollInterval)
        // Spotify may already be mid-ad when the setting is switched on.
        Task { @MainActor in await probe() }
    }

    private func endObserving() {
        if let notificationObserver {
            DistributedNotificationCenter.default().removeObserver(notificationObserver)
            self.notificationObserver = nil
        }
        stopPolling()
    }

    private func handleSettingChanged(enabled: Bool) {
        guard isRunning else { return }
        if enabled {
            beginObserving()
        } else {
            endObserving()
            // Turning the feature off must not leave the last ad's mute behind.
            restoreNowSynchronously()
        }
    }

    // MARK: - Probing

    private func probe() async {
        guard isRunning, Defaults[.muteSpotifyAds] else { return }
        guard consecutiveFailures < Self.maxConsecutiveFailures else { return }
        guard Self.isSpotifyRunning else {
            // Spotify quit. We can't hand the volume back now, but the pending
            // value is on disk and gets restored the next time it's running.
            // The timer keeps running (this check is free) so the feature comes
            // back by itself when Spotify does.
            state = .idle
            return
        }
        // Notification storms (play/pause/seek) collapse into one in-flight probe.
        guard !probeInFlight else { return }
        probeInFlight = true
        defer { probeInFlight = false }

        guard let snapshot = await readCurrentTrack() else {
            consecutiveFailures += 1
            if consecutiveFailures == Self.maxConsecutiveFailures {
                perchDebugLog(
                    "🎧 Spotify ad-mute: giving up after \(consecutiveFailures) failed AppleScript probes — "
                    + "Automation permission for Spotify is most likely denied."
                )
            }
            return
        }
        consecutiveFailures = 0

        let isAd = SpotifyAdDetector.isAd(snapshot.track)
        if !hasLoggedFirstSuccessfulProbe {
            hasLoggedFirstSuccessfulProbe = true
            perchDebugLog(
                "🎧 Spotify ad-mute: watching Spotify — volume \(snapshot.volume), "
                + "current track is \(isAd ? "an ad" : "music")."
            )
        }

        // One line per track change, recording exactly what Spotify reported and
        // how it was classified. This is what makes a missed ad diagnosable:
        // without it, "an ad played and nothing happened" gives no way to tell a
        // monitor that never looked from a detector that looked and said music.
        let trackIdentity = snapshot.track.id ?? "<no id>"
        if trackIdentity != lastLoggedTrackIdentity {
            lastLoggedTrackIdentity = trackIdentity
            perchDebugLog(
                "🎧 Spotify ad-mute: track changed → \(isAd ? "AD" : "music") | "
                + "id=\(trackIdentity) | artist=\"\(snapshot.track.artist)\" | "
                + "album=\"\(snapshot.track.album)\" | \(Int(snapshot.track.duration))s | "
                + "spotify volume \(snapshot.volume)"
            )
        }

        let observation = SpotifyAdMutePolicy.Observation(
            isAd: isAd,
            volume: snapshot.volume,
            adIdentity: isAd ? snapshot.track.id : nil,
            now: Date()
        )
        let decision = policy.decide(state: state, observation: observation)

        // Dropping a mute without restoring is the one transition that used to
        // happen in total silence — it looks identical to "nothing was ever
        // muted". It is how a mute that never stuck stayed invisible.
        if case .muted = state, case .idle = decision.state, case .none = decision.action {
            perchDebugLog(
                "🎧 Spotify ad-mute: LET GO — spotify volume is \(observation.volume), not our "
                + "\(policy.mutedVolume). Either the user moved it or the mute never took. "
                + "No restore will happen."
            )
        }
        state = decision.state
        // An ad still playing at the moment we restore means the cap fired, not
        // the ad ending — the two are worth telling apart in the log, because
        // only one of them is the feature working as intended.
        await apply(decision.action, forcedByTimeout: observation.isAd)
        syncPollingToState()
    }

    private func apply(_ action: SpotifyAdMutePolicy.Action, forcedByTimeout: Bool) async {
        switch action {
        case .none:
            return
        case let .mute(restoring):
            // Persisted BEFORE the mute, so a crash between the two lines still
            // leaves a value to give back.
            Defaults[.spotifyAdPendingRestoreVolume] = restoring
            let systemVolumeBeforeMute = Self.systemVolumePercent
            let readBack = await SpotifySoundVolumeScripting.setVolumeAndReadBack(policy.mutedVolume)
            let stuck = readBack == policy.mutedVolume
            perchDebugLog(
                "🎧 Spotify ad-mute: ad — spotify \(restoring)→\(policy.mutedVolume), "
                + "reads back \(readBack.map(String.init) ?? "unreadable")"
                + (stuck ? "" : " ⚠️ MUTE DID NOT STICK")
                + " | system \(systemVolumeBeforeMute)% untouched | will restore \(restoring)"
            )
        case let .restore(volume):
            await setSpotifyVolume(volume)
            Defaults[.spotifyAdPendingRestoreVolume] = nil
            // Read AFTER the restore: if we had muted the output device instead
            // of Spotify, this would still say 0 here.
            let systemVolumeAtRestore = Self.systemVolumePercent
            if forcedByTimeout {
                perchDebugLog(
                    "🎧 Spotify ad-mute: FAIL-SAFE — one ad held the mute past "
                    + "\(Int(policy.maxMuteDuration))s, force-restored SPOTIFY volume \(volume) while it was "
                    + "still playing. SYSTEM volume \(systemVolumeAtRestore)%."
                )
            } else {
                perchDebugLog(
                    "🎧 Spotify ad-mute: ad over — restored SPOTIFY volume to \(volume). "
                    + "SYSTEM volume \(systemVolumeAtRestore)%."
                )
            }
        }
    }

    private func syncPollingToState() {
        switch state {
        case .idle: startPolling(every: Self.idlePollInterval)
        case .muted: startPolling(every: Self.mutedPollInterval)
        }
    }

    /// Restarts the timer only when the cadence actually changes, so a poll that
    /// finds nothing new doesn't reset the clock it is running on.
    private func startPolling(every interval: TimeInterval) {
        guard pollInterval != interval || pollTimer == nil else { return }
        stopPolling()
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.probe() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        pollInterval = interval
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        pollInterval = nil
    }

    // MARK: - Restoring out of band

    /// Gives back a mute left behind by a previous session. Runs before the
    /// observer starts so the state machine begins from a clean, audible slate.
    private func restorePendingVolumeFromPreviousSession() {
        guard let pending = Defaults[.spotifyAdPendingRestoreVolume] else { return }
        guard Self.isSpotifyRunning else { return }  // Retried on a later launch.
        Self.setSpotifyVolumeSynchronously(pending)
        Defaults[.spotifyAdPendingRestoreVolume] = nil
        state = .idle
        perchDebugLog("🎧 Spotify ad-mute: restored volume \(pending) left muted by a previous session.")
    }

    /// Used on quit and on switching the feature off, where an async hop may
    /// never get to run.
    private func restoreNowSynchronously() {
        stopPolling()
        guard case let .muted(restoreVolume, _, _) = state else { return }
        state = .idle
        guard Self.isSpotifyRunning else { return }  // Pending value stays on disk.
        Self.setSpotifyVolumeSynchronously(restoreVolume)
        Defaults[.spotifyAdPendingRestoreVolume] = nil
    }

    // MARK: - Spotify bridge

    private static var isSpotifyRunning: Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == spotifyBundleIdentifier }
    }

    private struct Probe {
        let track: SpotifyTrackSnapshot
        let volume: Int
    }

    /// Every property is read in its own `try`, so one unsupported field (a
    /// future Spotify dropping `id`, say) degrades to the heuristic instead of
    /// failing the whole probe.
    private static let readCurrentTrackScript = """
    tell application "Spotify"
        set trackId to ""
        set trackArtist to ""
        set trackAlbum to ""
        set trackDuration to 0
        set appVolume to -1
        try
            set appVolume to sound volume
        end try
        try
            set trackId to id of current track
        end try
        try
            set trackArtist to artist of current track
        end try
        try
            set trackAlbum to album of current track
        end try
        try
            set trackDuration to duration of current track
        end try
        return {trackId, trackArtist, trackAlbum, trackDuration, appVolume}
    end tell
    """

    private func readCurrentTrack() async -> Probe? {
        guard let descriptor = try? await AppleScriptHelper.execute(Self.readCurrentTrackScript),
              descriptor.numberOfItems >= 5
        else { return nil }

        // Spotify's AppleScript dictionary documents `duration` as seconds and
        // then returns milliseconds. `SpotifyController` divides by 1000 too,
        // and the notch shows correct track times — trust the behavior, not the
        // dictionary.
        let durationMilliseconds = descriptor.atIndex(4)?.doubleValue ?? 0
        return Probe(
            track: SpotifyTrackSnapshot(
                id: descriptor.atIndex(1)?.stringValue,
                artist: descriptor.atIndex(2)?.stringValue ?? "",
                album: descriptor.atIndex(3)?.stringValue ?? "",
                duration: durationMilliseconds / 1000
            ),
            volume: Int(descriptor.atIndex(5)?.int32Value ?? -1)
        )
    }

    /// Both go through the media controller's `SpotifySoundVolumeScripting`, so
    /// there is exactly ONE command in the app that changes Spotify's volume.
    private func setSpotifyVolume(_ volume: Int) async {
        await SpotifySoundVolumeScripting.setVolume(volume)
    }

    private static func setSpotifyVolumeSynchronously(_ volume: Int) {
        if let failure = SpotifySoundVolumeScripting.setVolumeSynchronously(volume) {
            perchDebugLog("🎧 Spotify ad-mute: synchronous restore failed — \(failure)")
        }
    }

    /// The macOS output-device volume, read in-process from `VolumeManager` (no
    /// AppleScript, no Automation grant). Logged either side of every change we
    /// make so "did it mute my computer or Spotify?" is answered by the record
    /// rather than by reading the code.
    private static var systemVolumePercent: Int {
        Int((VolumeManager.shared.rawVolume * 100).rounded())
    }
}

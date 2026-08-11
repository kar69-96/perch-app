//
//  SpotifyAdDetector.swift
//  notch
//
//  Decides whether what Spotify is currently playing is an ad.
//
//  Pure Foundation on purpose — ads can't be summoned on demand, so this is the
//  piece that gets unit-tested (`scripts/run-swift-tests.sh`) rather than waited
//  on. Everything that needs AppleScript or app state lives in
//  `SpotifyAdMuteMonitor`.
//

import Foundation

/// What a single AppleScript probe of Spotify's current track told us.
struct SpotifyTrackSnapshot: Equatable {
    /// Spotify's own track identifier, e.g. `spotify:track:…` or `spotify:ad:…`.
    /// Nil or empty when the property couldn't be read.
    let id: String?
    let artist: String
    let album: String
    /// Seconds. Zero or negative means "not read".
    let duration: TimeInterval
}

enum SpotifyAdDetector {

    /// Ads carry an `ad` id. Everything else Spotify plays carries a kind we
    /// recognize, and a recognized kind is always trusted over the heuristic.
    private static let adPrefix = "spotify:ad"
    private static let knownNonAdPrefixes = ["spotify:track", "spotify:episode", "spotify:local"]

    /// The longest an untagged track may be before we stop believing it's an ad.
    /// Spotify's audio ads run ~15–30s; this leaves room without swallowing songs.
    private static let maxHeuristicAdDuration: TimeInterval = 40

    /// - Returns: true only when we have positive reason to believe this is an ad.
    ///   Every unknown falls through to false — muting music is far worse than
    ///   missing an ad, so this fails open in every ambiguous case.
    static func isAd(_ track: SpotifyTrackSnapshot) -> Bool {
        let id = normalized(track.id)

        if !id.isEmpty {
            if id.hasPrefix(adPrefix) { return true }
            // A recognized non-ad kind settles it, even if the metadata is bare
            // (untitled local files, artwork-less episodes).
            if knownNonAdPrefixes.contains(where: { id.hasPrefix($0) }) { return false }
        }

        // No id, or an id in a format Spotify hasn't shipped yet: fall back to
        // what an ad looks like — no artist, no album, and over in half a minute.
        return looksLikeAd(track)
    }

    private static func looksLikeAd(_ track: SpotifyTrackSnapshot) -> Bool {
        guard track.duration > 0, track.duration <= maxHeuristicAdDuration else { return false }
        return isBlank(track.artist) && isBlank(track.album)
    }

    private static func normalized(_ id: String?) -> String {
        (id ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isBlank(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

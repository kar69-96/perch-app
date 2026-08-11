//
//  SpotifyAdDetectorTests.swift
//  notch — pure-logic tests
//
//  Ads can't be summoned on demand, so the decision "is this an ad?" is a pure
//  function over a track snapshot and gets tested here instead of by waiting on
//  Spotify Free to serve one.
//

import Foundation

enum SpotifyAdDetectorTests {

    static func run() -> Bool {
        var t = TestRunner()

        // MARK: The primary signal — Spotify's own track id

        t.expectTrue(
            SpotifyAdDetector.isAd(.init(id: "spotify:ad:0000000000000000", artist: "", album: "", duration: 30)),
            "spotify:ad: id is an ad"
        )
        t.expectTrue(
            SpotifyAdDetector.isAd(.init(id: "  SPOTIFY:AD:abc  ", artist: "", album: "", duration: 30)),
            "id matching is case- and whitespace-insensitive"
        )
        t.expectFalse(
            SpotifyAdDetector.isAd(.init(id: "spotify:track:4uLU6hMCjMI75M1A2tKUQC", artist: "Rick Astley", album: "Whenever", duration: 213)),
            "spotify:track: id is music"
        )
        t.expectFalse(
            SpotifyAdDetector.isAd(.init(id: "spotify:episode:512ojhOuo1ktJprKbVcKyQ", artist: "", album: "", duration: 30)),
            "podcast episode is not an ad even when it looks like one"
        )
        t.expectFalse(
            SpotifyAdDetector.isAd(.init(id: "spotify:local:::Untitled:12", artist: "", album: "", duration: 20)),
            "a short untagged local file is not an ad — an explicit id always wins over the heuristic"
        )

        // MARK: The fallback heuristic — only when the id tells us nothing

        t.expectTrue(
            SpotifyAdDetector.isAd(.init(id: nil, artist: "", album: "", duration: 25)),
            "no id + no artist/album + short = ad"
        )
        t.expectTrue(
            SpotifyAdDetector.isAd(.init(id: "", artist: "   ", album: "", duration: 25)),
            "empty id is treated as no id; whitespace-only artist is empty"
        )
        t.expectFalse(
            SpotifyAdDetector.isAd(.init(id: nil, artist: "", album: "", duration: 300)),
            "a long untagged track is not an ad"
        )
        t.expectFalse(
            SpotifyAdDetector.isAd(.init(id: nil, artist: "Aphex Twin", album: "", duration: 25)),
            "a named artist is never an ad"
        )
        t.expectFalse(
            SpotifyAdDetector.isAd(.init(id: nil, artist: "", album: "Selected Ambient Works", duration: 25)),
            "a named album is never an ad"
        )

        // MARK: Fail open — an unknown track must never be muted

        t.expectFalse(
            SpotifyAdDetector.isAd(.init(id: nil, artist: "", album: "", duration: 0)),
            "duration 0 means we didn't read anything — never mute on no information"
        )
        t.expectFalse(
            SpotifyAdDetector.isAd(.init(id: nil, artist: "", album: "", duration: -1)),
            "a nonsense duration never mutes"
        )
        t.expectFalse(
            SpotifyAdDetector.isAd(.init(id: "some-future-format", artist: "Boards of Canada", album: "Geogaddi", duration: 200)),
            "an unrecognized id format falls back to the heuristic, which says music"
        )

        return t.report(suite: "SpotifyAdDetector")
    }
}

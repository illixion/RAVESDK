import Foundation
import Testing
@testable import RAVEWatch

@Suite("RAVEWatch")
struct RAVEWatchTests {
    @Test("NowPlaying round-trips through WatchConnectivity dictionary")
    func nowPlayingRoundTrip() {
        let published = Date(timeIntervalSince1970: 1_700_000_000)
        let original = RAVEWatchNowPlaying(
            itemId: "track-42",
            serverId: 7,
            title: "Midnight City",
            subtitle: "M83",
            chapterTitle: "Intro",
            artworkURL: URL(string: "https://example.com/art.jpg"),
            position: 12.5,
            duration: 243.0,
            rate: 1.0,
            publishedAt: published,
            chapters: [
                RAVEWatchChapter(id: "c1", title: "Intro", start: 0),
                RAVEWatchChapter(id: "c2", title: "Chorus", start: 60),
            ]
        )
        let dict = original.toDictionary()
        let decoded = RAVEWatchNowPlaying(dictionary: dict)
        #expect(decoded == original)
    }

    @Test("NowPlaying extrapolates position and chapter index")
    func extrapolationAndChapters() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let np = RAVEWatchNowPlaying(
            itemId: "ep-1",
            title: "Episode",
            subtitle: "Podcast",
            position: 50,
            duration: 120,
            rate: 1.0,
            publishedAt: t0,
            chapters: [
                RAVEWatchChapter(id: "c1", title: "Start", start: 0),
                RAVEWatchChapter(id: "c2", title: "Middle", start: 60),
            ]
        )
        #expect(np.extrapolatedPosition(at: t0.addingTimeInterval(15)) == 65)
        #expect(np.chapterIndex(at: t0.addingTimeInterval(15)) == 1)
        // Clamps to duration
        #expect(np.extrapolatedPosition(at: t0.addingTimeInterval(200)) == 120)
    }

    @Test("Legacy Worldcast dictionary keys decode cleanly")
    func legacyWorldcastKeys() {
        let dict: [String: Any] = [
            "episodeId": "ep-99",
            "title": "Show",
            "feedTitle": "Feed",
            "position": 10.0,
            "duration": 100.0,
            "rate": 0.0,
            "publishedAt": 1_700_000_000.0,
        ]
        let decoded = RAVEWatchNowPlaying(dictionary: dict)
        #expect(decoded?.itemId == "ep-99")
        #expect(decoded?.subtitle == "Feed")
    }
}

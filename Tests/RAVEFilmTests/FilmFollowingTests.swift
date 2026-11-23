import CoreMedia
import Foundation
import Testing
@testable import RAVEFilm

/// The film engine following another player's clock (`loadFollowing`).
@Suite @MainActor struct FilmFollowingTests {
    @Test func aClockOnlyPictureIsPrimedAndBufferedAtOnce() {
        let video = FilmVideoPlayer()
        video.loadClock(durationSeconds: 120, startAt: 30)
        #expect(video.isLoaded)
        #expect(video.isClockOnly)
        #expect(video.isPrimed)
        #expect(video.duration == 120)
        #expect(video.bufferedUntil == 120)
        #expect(abs(video.currentTime - 30) < 0.001)
        video.seek(to: 60, resume: false)
        #expect(video.isPrimed)
        #expect(abs(video.currentTime - 60) < 0.001)
    }

    @Test func aClockOnlyPictureRunsWhereItIsStarted() async throws {
        let video = FilmVideoPlayer()
        video.loadClock(durationSeconds: 120)
        let host = CMClockGetTime(CMClockGetHostTimeClock())
        video.start(filmTime: 10, atHostTime: host)
        try await Task.sleep(for: .milliseconds(200))
        #expect(video.currentTime > 10.15 && video.currentTime < 10.5)
    }

    @Test func loadingAPictureLeavesClockOnlyMode() {
        let video = FilmVideoPlayer()
        video.loadClock(durationSeconds: 120)
        video.load(StillPicture(), startAt: 0)
        #expect(!video.isClockOnly)
        #expect(video.duration == 5)
    }

    @Test func anOutsideClockChangesNothingUntilLoadedToFollow() {
        guard #available(macOS 15.0, *) else { return }
        let film = FilmPlayer()
        film.video.loadClock(durationSeconds: 120)
        // Not loaded to follow: an outside clock changes nothing.
        film.follow(filmTime: 20, atHostTime: CMClockGetTime(CMClockGetHostTimeClock()), rate: 1)
        #expect(!film.isPlaying)
    }
}

private final class StillPicture: FilmPictureSource, @unchecked Sendable {
    var durationSeconds: Double { 5 }
    var frameRate: Double { 24 }
    var summary: String { "still" }
    func frames(from filmTime: Double, stereo: Bool) -> AsyncThrowingStream<FilmPictureFrame, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

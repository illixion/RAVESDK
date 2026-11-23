/*
 RAVE SDK - object audio that follows an AVPlayer

 A film's picture can come from an ordinary `AVPlayer` (an app's video
 window: its own HLS item, renderer, Smooth Motion and chrome) while its
 sound is `FilmPlayer`'s object audio. The `AVPlayer` owns the transport;
 this ties the two:

 - Its item's timebase is read on every rate change and time jump (play,
   pause, seek, a stall, a speed change, a new item) and handed to
   `FilmPlayer.follow(filmTime:atHostTime:rate:)` as an exact film time to
   host time mapping, or to `followPaused(at:)`. The player runs on the host
   clock (`sourceClock`) while followed, so the mapping can't drift; a check
   twice a second re-anchors if it ever does (> 40 ms).
 - The sound can't start where it has no segment yet: `FilmPlayer` asks for
   a hold, and this pauses the player until the segment is in, then plays it
   again. A pause or play the person makes during a hold is kept: a play is
   held over, a pause wins. A follower made `startsHeld` holds the player
   from the start, while the film's sound loads, until `start()`. A host
   whose player resumes itself after a pause it didn't ask for (the app's
   video window does) passes `hold`, its own hold: it then holds through
   that, which keeps the person's play or pause intent, and this leaves
   the rate alone.
 - The player's own sound is kept at volume 0 (whatever sets it), so only the
   objects are heard; the app hands the listening volume and mute to
   `FilmPlayer` (`volume`, `isMuted`). Detaching gives the volume back.
 */

import AVFoundation
import CoreMedia
import DebugLog
import Foundation

@available(macOS 15.0, iOS 18.0, tvOS 26.0, *)
@MainActor
public final class FilmAVPlayerFollower {
    public let player: AVPlayer
    public let film: FilmPlayer
    /// The person's volume for the player, given back on `detach`.
    private let originalVolume: Float
    private var observations: [NSKeyValueObservation] = []
    private var timebaseObservers: [NSObjectProtocol] = []
    private weak var observedTimebase: CMTimebase?
    private var checkTask: Task<Void, Never>?
    /// The sound asked the player to stop.
    private var held = false
    /// Playing when the hold began, or asked to play during it.
    private var resumeAfterHold = false
    /// The rate this follower last set, until its change is reported, so it
    /// isn't read as the person's (reports arrive later, on the main actor).
    private var ownRate: Float?
    private var lastMapping: (time: Double, host: Double, rate: Double)?
    private var detached = false
    private let hostHold: ((Bool) -> Void)?
    private let logger = DebugLogger(subsystem: "com.illixion.hypnos", category: "FilmFollower")

    /// - Parameter startsHeld: the film's sound is still loading: hold the
    ///   player until `start()`.
    /// - Parameter hold: the host's way to hold and release the player; nil
    ///   holds by setting its rate.
    public init(player: AVPlayer, film: FilmPlayer, startsHeld: Bool = false, hold: ((Bool) -> Void)? = nil) {
        self.player = player
        self.film = film
        self.hostHold = hold
        originalVolume = player.volume
        player.volume = 0
        player.sourceClock = CMClockGetHostTimeClock()
        if startsHeld { setHeld(true) } else { film.onFollowHold = { [weak self] held in self?.setHeld(held) } }
        observations = [
            // Each handed to the main actor, never handled where AVFoundation
            // reports it (see `observeTimebase`).
            player.observe(\.volume, options: [.new]) { [weak self] _, _ in
                // Something (the window's volume control) gave the player its
                // sound back; only the objects may be heard.
                Task { @MainActor [weak self] in
                    guard let self, !self.detached, self.player.volume != 0 else { return }
                    self.player.volume = 0
                }
            },
            player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.observeTimebase() }
            },
            player.observe(\.rate, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.rateChanged() }
            },
        ]
        observeTimebase()
        if !held { sync() }
        checkTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                self?.checkDrift()
            }
        }
    }

    /// The film's sound is loaded (`FilmPlayer.loadFollowing`): follow the
    /// player from here, releasing a `startsHeld` hold.
    public func start() {
        film.onFollowHold = { [weak self] held in self?.setHeld(held) }
        if held { setHeld(false) } else { sync() }
    }

    /// Stops following and gives the player its sound back.
    public func detach() {
        detached = true
        checkTask?.cancel()
        observations.forEach { $0.invalidate() }
        observations = []
        removeTimebaseObservers()
        if film.onFollowHold != nil { film.onFollowHold = nil }
        if held {
            if let hostHold { hostHold(false) } else if resumeAfterHold { setRate(film.speed) }
        }
        held = false
        player.sourceClock = nil
        player.volume = originalVolume
    }

    // MARK: Clock

    private func observeTimebase() {
        removeTimebaseObservers()
        guard let timebase = player.currentItem?.timebase else { return }
        observedTimebase = timebase
        let center = NotificationCenter.default
        // Taken on the posting thread and handed to the main actor later:
        // CoreMedia posts these synchronously, holding the timebase's lock,
        // so an observer on `.main` made it wait for the main thread, which
        // was itself waiting on that lock reading the item's time (a hang on
        // the Mac, 2026-11-23).
        for name in [kCMTimebaseNotification_EffectiveRateChanged, kCMTimebaseNotification_TimeJumped] {
            timebaseObservers.append(center.addObserver(forName: NSNotification.Name(name as String), object: timebase, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in self?.sync() }
            })
        }
        if !held { sync() }
    }

    private func removeTimebaseObservers() {
        timebaseObservers.forEach { NotificationCenter.default.removeObserver($0) }
        timebaseObservers = []
        observedTimebase = nil
    }

    /// The player's film time now and its host time, with the rate it runs at.
    private func mapping() -> (time: Double, host: CMTime, rate: Double)? {
        guard let timebase = player.currentItem?.timebase else { return nil }
        let host = CMClockGetTime(CMClockGetHostTimeClock())
        let time = CMSyncConvertTime(host, from: CMClockGetHostTimeClock(), to: timebase)
        guard time.isNumeric else { return nil }
        return (time.seconds, host, CMTimebaseGetRate(timebase))
    }

    /// Hands the player's clock to the sound.
    private func sync() {
        guard !detached else { return }
        if player.currentItem?.timebase !== observedTimebase, player.currentItem?.timebase != nil {
            observeTimebase()
            return
        }
        guard let now = mapping() else { return }
        if now.rate > 0, film.isPlaying, !film.analysisBuffering, let last = lastMapping, last.rate == now.rate,
           abs(last.time + (now.host.seconds - last.host) * last.rate - now.time) < 0.002 {
            // The same clock reported twice (its rate and its timebase both
            // say so): the sound is anchored to it already.
            return
        }
        lastMapping = (now.time, now.host.seconds, now.rate)
        if now.rate > 0 {
            film.follow(filmTime: now.time, atHostTime: now.host, rate: now.rate)
        } else if !held {
            film.followPaused(at: now.time)
        }
    }

    /// Re-anchors when the sound and the picture's clocks part (they share
    /// the host clock, so this is for a jump the notifications missed).
    private func checkDrift() {
        // An item's timebase exists only once it is ready.
        if let timebase = player.currentItem?.timebase, timebase !== observedTimebase {
            observeTimebase()
            return
        }
        guard !held, let now = mapping(), now.rate > 0, film.isPlaying else { return }
        let gap = abs(film.video.currentTime - now.time)
        if gap > 0.04 {
            logger.info("Picture and sound clocks \(gap * 1000, format: .fixed(precision: 0)) ms apart; re-anchoring")
            sync()
        }
    }

    // MARK: Holding

    private func rateChanged() {
        guard !detached else { return }
        if let own = ownRate {
            ownRate = nil
            if player.rate == own { return }
        }
        if held, hostHold == nil {
            // The person's choice during a hold: play waits for the sound,
            // pause is kept.
            resumeAfterHold = player.rate > 0
            if player.rate > 0 { setRate(0) }
        }
    }

    private func setHeld(_ newValue: Bool) {
        guard newValue != held else { return }
        if newValue {
            held = true
            logger.info("Holding the picture for the sound")
            if let hostHold { hostHold(true); return }
            resumeAfterHold = player.rate > 0 || player.timeControlStatus != .paused
            if player.rate > 0 { setRate(0) }
        } else {
            held = false
            logger.info("Sound ready")
            if let hostHold {
                // The host plays again if it meant to; its restart re-anchors.
                hostHold(false)
                sync()
                return
            }
            if resumeAfterHold { setRate(film.speed) } else { sync() }
        }
    }

    private func setRate(_ rate: Double) {
        ownRate = Float(rate)
        player.rate = Float(rate)
    }
}

/*
 Hypnos - Atmos object audio, streamed from the Atmos Objects plugin

 The plugin decodes a film's TrueHD track into its Atmos elements (beds and
 objects) and serves them live from wherever playback is: a layout
 (scene.json), then fixed-length segments as FLAC channel groups plus an
 events file (positions and gains) that opens with a snapshot of every
 element, so a segment stands alone. See JellyfinPlugin/README.md.

 Each element plays through its own RealityKit `AudioGeneratorController`
 (or PHASE pull stream), whose render callback reads here. They must stay
 sample-locked to each other: objects are clusters of one mix, and a few ms
 of skew between them comb-filters. Each renderer runs on its own sample
 timeline, so every channel plays the scene frame the host clock says is
 due, through RAVESpatialAudio's `RAVEHostClockAligner` (which holds the
 measurements, and the re-anchor that recovers from a renderer stall —
 PHASE on tvOS stalled ~1.7 s right after start, which left the sound that
 far behind the picture). It lived here until Longwave's Moonlight
 surround needed the same alignment.

 The anchor is chosen by the transport (`start(at:anchorHostTime:)`): "scene
 frame F plays at host time H". Choosing it up front, rather than taking
 whichever render comes first, is what lets the picture be scheduled
 against the same instant. Renders stamped before H are silent.

 Moved from the app's Atmos spike (Services/AtmosSpike.swift), which keeps
 its own copy until the film player replaces it.
 */

import DebugLog
import AVFoundation
import Foundation
import os
import RAVESpatialAudio
import RealityKit
import RAVEMedia
import Synchronization

// MARK: - Scene layout and tracks

public struct AtmosScene: Decodable, Sendable {
    public struct Element: Decodable, Sendable {
        public let id: Int
        public let channel: Int
        public let kind: String
        public let bedChannel: String?

        public var isBed: Bool { kind == "bed" }

        public init(id: Int, channel: Int, kind: String, bedChannel: String?) {
            self.id = id
            self.channel = channel
            self.kind = kind
            self.bedChannel = bedChannel
        }
    }

    public struct Event: Decodable, Sendable {
        let id: Int
        let t: Int
        let ramp: Int
        let gain: Double
        let pos: [Double]?

        /// `t` and `ramp` in scene frames, `gain` in dB, `pos` a DAMF room
        /// position (x right, y front, z up) or nil to keep the last.
        public init(id: Int, t: Int, ramp: Int, gain: Double, pos: [Double]?) {
            self.id = id
            self.t = t
            self.ramp = ramp
            self.gain = gain
            self.pos = pos
        }
    }

    public let sampleRate: Int
    public let elements: [Element]
    public let frameCount: Int
    public let segmentFrames: Int
    public let segmentCount: Int
    /// Audio channels carried by each group's FLAC file, in file channel order.
    public let groups: [[Int]]
    /// Container time of scene frame 0 (the TrueHD track's first access unit).
    public let startSeconds: Double
    /// Lossy codecs the plugin's `Segments/{n}/Bundle` serves; nil from a
    /// plugin that predates bundles (FLAC only).
    public let bundleCodecs: [String]?

    public init(sampleRate: Int, elements: [Element], frameCount: Int, segmentFrames: Int, segmentCount: Int,
                groups: [[Int]], startSeconds: Double, bundleCodecs: [String]? = nil) {
        self.bundleCodecs = bundleCodecs
        self.sampleRate = sampleRate
        self.elements = elements
        self.frameCount = frameCount
        self.segmentFrames = segmentFrames
        self.segmentCount = segmentCount
        self.groups = groups
        self.startSeconds = startSeconds
    }
}

/// One element's position/gain timeline within a segment, sampled by frame.
public struct AtmosElementTrack: Sendable {
    struct Keyframe: Sendable {
        let t: Int
        let ramp: Int
        let pos: SIMD3<Float>
        let gainDB: Float
    }

    let keyframes: [Keyframe]

    init(events: [AtmosScene.Event]) {
        var last = SIMD3<Float>(0, 1, 0)
        keyframes = events.sorted { $0.t < $1.t }.map { event in
            if let p = event.pos, p.count == 3 {
                last = SIMD3(Float(p[0]), Float(p[1]), Float(p[2]))
            }
            return Keyframe(t: event.t, ramp: event.ramp, pos: last, gainDB: Float(event.gain))
        }
    }

    /// DAMF room position (x −1 left…+1 right, y −1 back…+1 front, z 0 ear…1 ceiling) and gain in dB.
    public func state(at frame: Int) -> (pos: SIMD3<Float>, gainDB: Float) {
        guard let first = keyframes.first else { return (SIMD3(0, 1, 0), 0) }
        var lo = 0, hi = keyframes.count - 1, index = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if keyframes[mid].t <= frame { index = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        guard index >= 0 else { return (first.pos, first.gainDB) }
        let key = keyframes[index]
        guard index > 0, key.ramp > 0, frame < key.t + key.ramp else { return (key.pos, key.gainDB) }
        let prev = keyframes[index - 1]
        let u = Float(frame - key.t) / Float(key.ramp)
        return (prev.pos + (key.pos - prev.pos) * u, prev.gainDB + (key.gainDB - prev.gainDB) * u)
    }
}

// MARK: - Render side

/// The decoded PCM plus everything the render callbacks touch. The main
/// actor writes targets (gain, transport); render threads write telemetry
/// (levels, playhead). Plain-pointer fields are single-writer and read
/// racily for display only.
///
/// Samples live in slots, each holding one segment of interleaved Int16
/// frames for every channel, refilled by `AtmosSegmentStreamer` as the
/// playhead moves.
// Synchronization.Atomic; the package floor stays at macOS 14.
@available(macOS 15.0, iOS 18.0, tvOS 26.0, *)
public final class AtmosObjectAudio: @unchecked Sendable {
    public final class Slot: @unchecked Sendable {
        /// Segment held, −1 while empty or being refilled. A writer stores
        /// −1 before touching `samples` and the new index after.
        let segment = Atomic<Int>(-1)
        let samples: UnsafeMutablePointer<Int16>

        init(capacity: Int) {
            samples = .allocate(capacity: capacity)
            samples.initialize(repeating: 0, count: capacity)
        }

        deinit { samples.deallocate() }
    }

    public let channelCount: Int
    public let frameCount: Int
    public let sampleRate: Double
    public let segmentFrames: Int
    let slots: [Slot]
    /// Channel-0 buffers that needed a segment no slot held.
    public let underruns = Atomic<Int>(0)

    let playing = Atomic<Bool>(false)
    /// Host time at which `startFrame` plays; 0 = take the first render's.
    let anchorHostTime = Atomic<UInt64>(0)
    let startFrame = Atomic<Int>(0)
    /// Latest frame rendered by channel 0 (UI clock).
    public let playhead = Atomic<Int>(0)
    /// Frames rendered by channel 0 since load, for measuring the real render rate.
    public let renderedFrames = Atomic<Int>(0)
    public let fallbackRenders = Atomic<Int>(0)
    /// Per-channel host-clock alignment (offsets, drift, re-anchors).
    public let alignment: RAVEHostClockAligner
    /// Plays the scene at another speed, at its own pitch (`start(at:anchorHostTime:speed:)`).
    let stretch: FilmTimeStretch
    /// The channels the stretch lines its grains up on: every one but the LFE.
    private let referenceChannels: [Int]

    /// The listener's EQ, run on every element's samples (the filter is linear, so the same one on
    /// each object is the EQ on the mix) and on the room reverb's outputs, which follow the
    /// elements' channels. It does nothing until a host hands it to a `RAVEAudioEQ`
    /// (`FilmPlayer.audioEQ`).
    public let equalizer: EQProcessor

    /// Linear gain targets, written by the main actor.
    let targetGain: UnsafeMutablePointer<Float>
    private let currentGain: UnsafeMutablePointer<Float>
    /// Peak |sample| per channel since the UI last read it.
    let peak: UnsafeMutablePointer<Float>

    /// Real-time Stable Audio dynamics across object channels: speech-carrying
    /// objects are levelled without ducking, while non-speech bed/effects duck
    /// under active dialogue.
    public let stableAudioEnabled = Atomic<Bool>(false)
    private let stableTargetGain = Atomic<UInt32>(Float(1).bitPattern)
    private let stableEnvelopeDB = Atomic<UInt32>(Float(-60).bitPattern)
    private let stableSpeechActive = Atomic<UInt32>(Float(0).bitPattern)
    private let stableSpeechLevelDB = Atomic<UInt32>(Float(-27).bitPattern)
    private let renderRMS: UnsafeMutablePointer<Float>
    private let renderVoiceRMS: UnsafeMutablePointer<Float>
    private let channelSpeechScore: UnsafeMutablePointer<Float>
    private let voiceHPState: UnsafeMutablePointer<Float>
    private let voiceHPPrevIn: UnsafeMutablePointer<Float>
    private let voiceLPState: UnsafeMutablePointer<Float>
    private let currentStableGain: UnsafeMutablePointer<Float>

    /// Slots for `scene` within `budgetBytes` of samples: six for a typical
    /// scene (a dozen elements, 10 s segments: 11.5 MB a slot), down to three
    /// when a slot is large, as one with a hundred or more channels is
    /// (128 channels of 10 s: 123 MB a slot).
    public static func slotCount(for scene: AtmosScene, budgetBytes: Int = 256 << 20) -> Int {
        let slotBytes = max(1, scene.segmentFrames * scene.elements.count * MemoryLayout<Int16>.size)
        return min(6, max(3, budgetBytes / slotBytes))
    }

    public convenience init(scene: AtmosScene) {
        self.init(scene: scene, slotCount: Self.slotCount(for: scene))
    }

    public init(scene: AtmosScene, slotCount: Int) {
        channelCount = scene.elements.count
        let reference = scene.elements
            .filter { !($0.isBed && ($0.bedChannel?.uppercased().hasPrefix("LFE") ?? false)) }
            .map(\.channel)
        referenceChannels = reference.isEmpty ? Array(0 ..< scene.elements.count) : reference
        frameCount = scene.frameCount
        sampleRate = Double(scene.sampleRate)
        segmentFrames = scene.segmentFrames
        slots = (0 ..< slotCount).map { _ in Slot(capacity: scene.segmentFrames * scene.elements.count) }

        targetGain = .allocate(capacity: channelCount)
        targetGain.initialize(repeating: 1, count: channelCount)
        currentGain = .allocate(capacity: channelCount)
        currentGain.initialize(repeating: 1, count: channelCount)
        peak = .allocate(capacity: channelCount)
        peak.initialize(repeating: 0, count: channelCount)
        renderRMS = .allocate(capacity: channelCount)
        renderRMS.initialize(repeating: 0, count: channelCount)
        renderVoiceRMS = .allocate(capacity: channelCount)
        renderVoiceRMS.initialize(repeating: 0, count: channelCount)
        channelSpeechScore = .allocate(capacity: channelCount)
        channelSpeechScore.initialize(repeating: 0, count: channelCount)
        voiceHPState = .allocate(capacity: channelCount)
        voiceHPState.initialize(repeating: 0, count: channelCount)
        voiceHPPrevIn = .allocate(capacity: channelCount)
        voiceHPPrevIn.initialize(repeating: 0, count: channelCount)
        voiceLPState = .allocate(capacity: channelCount)
        voiceLPState.initialize(repeating: 0, count: channelCount)
        currentStableGain = .allocate(capacity: channelCount)
        currentStableGain.initialize(repeating: 1, count: channelCount)
        // Drift that forces a re-anchor: 50 ms, well past buffer-to-buffer
        // jitter, well inside what reads as out of sync.
        alignment = RAVEHostClockAligner(channelCount: channelCount, sampleRate: sampleRate, reanchorSeconds: 0.05)
        stretch = FilmTimeStretch(sampleRate: sampleRate)
        equalizer = EQProcessor(channelCount: scene.elements.count + FilmRoomReverb.outputCount, sampleRate: sampleRate)
    }

    deinit {
        targetGain.deallocate()
        currentGain.deallocate()
        peak.deallocate()
        renderRMS.deallocate()
        renderVoiceRMS.deallocate()
        channelSpeechScore.deallocate()
        voiceHPState.deallocate()
        voiceHPPrevIn.deallocate()
        voiceLPState.deallocate()
        currentStableGain.deallocate()
    }

    /// Plays scene frame `frame` at host time `anchorHostTime` (mach ticks);
    /// 0 means at the first render. From there `speed` scene frames play
    /// per output frame, time-stretched so the pitch stays (`FilmTimeStretch`).
    public func start(at frame: Int, anchorHostTime anchor: UInt64 = 0, speed: Double = 1) {
        playing.store(false, ordering: .sequentiallyConsistent)
        let clamped = max(0, min(frame, frameCount - 1))
        startFrame.store(clamped, ordering: .sequentiallyConsistent)
        anchorHostTime.store(anchor, ordering: .sequentiallyConsistent)
        stretch.restart(speed: speed)
        alignment.reset(fallbackFrame: Int64(clamped))
        playhead.store(clamped, ordering: .relaxed)
        playing.store(true, ordering: .sequentiallyConsistent)
    }

    public func pause() {
        playing.store(false, ordering: .sequentiallyConsistent)
    }

    /// Scene frames played per output frame, as the last start set it.
    public var speed: Double { stretch.speed }

    /// The output timeline frame (the aligner's: `startFrame` plus frames
    /// rendered since the anchor) playing scene frame `frame`; the same
    /// frame at speed 1.
    func outputFrame(forScene frame: Int) -> Int {
        let speed = stretch.speed
        guard speed != 1 else { return frame }
        let start = startFrame.load(ordering: .relaxed)
        return start + Int((Double(frame - start) / speed).rounded())
    }

    /// The scene frame output frame `frame` plays around, for the playhead.
    func sceneFrame(forOutput frame: Int, speed: Double, start: Int) -> Int {
        speed == 1 ? frame : start + Int((Double(frame - start) * speed).rounded())
    }

    /// The stretch's reference: every channel but the LFE at unit gain, for
    /// `count` frames from scene frame `from` (absolute), silent where no
    /// slot holds the segment.
    func downmix(from: Int, count: Int, into out: UnsafeMutablePointer<Float>) {
        let stride = channelCount
        let start = startFrame.load(ordering: .relaxed)
        let scale: Float = 1.0 / 32768.0
        var cachedSegment = -1
        var cached: UnsafePointer<Int16>?
        for i in 0 ..< count {
            let f = from + i
            out[i] = 0
            guard f >= start, f < frameCount else { continue }
            let segment = f / segmentFrames
            if segment != cachedSegment {
                cachedSegment = segment
                cached = samples(forSegment: segment)
            }
            guard let cached else { continue }
            let base = (f - segment * segmentFrames) * stride
            var sum: Float = 0
            for ch in referenceChannels { sum += Float(cached[base + ch]) }
            out[i] = sum * scale
        }
    }

    /// One channel's sample at scene frame `f` through a one-segment cache;
    /// silent before `start`, past the end and where no slot holds the segment.
    @inline(__always)
    func sample(channel ch: Int, frame f: Int, start: Int,
                cache: inout (segment: Int, samples: UnsafePointer<Int16>?), missing: inout Bool) -> Int16 {
        guard f >= start, f < frameCount else { return 0 }
        let segment = f / segmentFrames
        if segment != cache.segment {
            cache = (segment, samples(forSegment: segment))
            if cache.samples == nil { missing = true }
        }
        guard let samples = cache.samples else { return 0 }
        return samples[(f - segment * segmentFrames) * channelCount + ch]
    }

    @inline(__always)
    func samples(forSegment segment: Int) -> UnsafePointer<Int16>? {
        for slot in slots where slot.segment.load(ordering: .acquiring) == segment {
            return UnsafePointer(slot.samples)
        }
        return nil
    }

    public func isResident(_ segment: Int) -> Bool { samples(forSegment: segment) != nil }

    /// The generator callback for one element. Built here, in a nonisolated
    /// context, on purpose: a closure written inside a `@MainActor` view
    /// inherits main-actor isolation, and Swift 6 then traps on the audio
    /// thread's first call — which is how the spike's first device run died.
    public func renderHandler(channel: Int) -> Audio.GeneratorRenderHandler {
        { isSilence, timestamp, frameCount, output in
            self.render(channel: channel, isSilence: isSilence, timestamp: timestamp,
                        frameCount: frameCount, output: output)
        }
    }

    /// The host time `startFrame` plays at; the first render to ask, with
    /// none chosen, makes its own the anchor.
    @inline(__always)
    func resolvedAnchor(hostTime: UInt64) -> UInt64 {
        let anchor = anchorHostTime.load(ordering: .acquiring)
        guard anchor == 0 else { return anchor }
        let (exchanged, original) = anchorHostTime.compareExchange(
            expected: 0, desired: hostTime, ordering: .acquiringAndReleasing
        )
        return exchanged ? hostTime : original
    }

    func render(
        channel ch: Int,
        isSilence: UnsafeMutablePointer<ObjCBool>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        frameCount count: AVAudioFrameCount,
        output: UnsafeMutablePointer<AudioBufferList>
    ) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(output)
        let n = Int(count)
        guard playing.load(ordering: .relaxed) else {
            for buffer in buffers { memset(buffer.mData, 0, Int(buffer.mDataByteSize)) }
            isSilence.pointee = true
            return noErr
        }

        let start = startFrame.load(ordering: .relaxed)
        let frame: Int
        let flags = timestamp.pointee.mFlags
        if flags.contains(.sampleTimeValid), flags.contains(.hostTimeValid) {
            let sampleTime = Int64(timestamp.pointee.mSampleTime)
            let hostTime = timestamp.pointee.mHostTime
            let anchor = resolvedAnchor(hostTime: hostTime)
            let due = alignment.timelineFrame(hostTime: hostTime, anchorFrame: Int64(start), anchorHostTime: anchor)
            frame = Int(alignment.frame(channel: ch, sampleTime: sampleTime, timelineFrame: due))
        } else {
            frame = Int(alignment.fallbackFrame(channel: ch, count: n))
            fallbackRenders.add(1, ordering: .relaxed)
        }

        let from = currentGain[ch]
        let to = targetGain[ch]
        let step = (to - from) / Float(max(n, 1))
        var gain = from
        var localPeak: Float = 0
        let scale: Float = 1.0 / 32768.0
        let stride = channelCount
        let total = frameCount

        guard let out = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
        var cachedSegment = -1
        var cached: UnsafePointer<Int16>?
        var missing = false
        let speed = stretch.speed
        if speed == 1 {
            for i in 0 ..< n {
                let f = frame + i
                var value: Float = 0
                // Silent before the anchor's frame, so a scheduled start begins on time.
                if f >= start, f < total {
                    let segment = f / segmentFrames
                    if segment != cachedSegment {
                        cachedSegment = segment
                        cached = samples(forSegment: segment)
                        if cached == nil { missing = true }
                    }
                    if let cached {
                        value = Float(cached[(f - segment * segmentFrames) * stride + ch]) * scale * gain
                    }
                }
                out[i] = value
                localPeak = max(localPeak, abs(value))
                gain += step
            }
        } else {
            // Two grains under every frame, each with a segment cache of its own
            // (they straddle segment boundaries apart).
            let generation = stretch.generation
            var cursor = FilmTimeStretch.Cursor()
            var cacheA: (segment: Int, samples: UnsafePointer<Int16>?) = (-1, nil)
            var cacheB: (segment: Int, samples: UnsafePointer<Int16>?) = (-1, nil)
            for i in 0 ..< n {
                let output = frame + i - start
                var value: Float = 0
                // Silent before the anchor, as at speed 1.
                if output >= 0 {
                    let taps = stretch.taps(output: output, cursor: &cursor, generation: generation, speed: speed) { from, count, into in
                        downmix(from: start + from, count: count, into: into)
                    }
                    let a = Float(sample(channel: ch, frame: start + taps.a, start: start, cache: &cacheA, missing: &missing))
                    let b = Float(sample(channel: ch, frame: start + taps.b, start: start, cache: &cacheB, missing: &missing))
                    value = (a * taps.wa + b * taps.wb) * scale * gain
                }
                out[i] = value
                localPeak = max(localPeak, abs(value))
                gain += step
            }
        }
        currentGain[ch] = to
        equalizer.process(channel: ch, samples: out, count: n)

        // Update this channel's full-band + voice-band (250 Hz - 3.5 kHz) RMS
        // for speech-aware Stable Audio dynamics.
        let sr = Float(max(sampleRate, 8000))
        let hpAlpha = exp(-2 * Float.pi * 250 / sr)
        let lpAlpha = 1 - exp(-2 * Float.pi * 3500 / sr)
        var hpY = voiceHPState[ch]
        var hpPrevX = voiceHPPrevIn[ch]
        var lpY = voiceLPState[ch]
        var sumSq: Float = 0
        var voiceSq: Float = 0
        for i in 0 ..< n {
            let s = out[i]
            sumSq += s * s
            hpY = hpAlpha * (hpY + s - hpPrevX)
            hpPrevX = s
            lpY += (hpY - lpY) * lpAlpha
            voiceSq += lpY * lpY
        }
        voiceHPState[ch] = hpY
        voiceHPPrevIn[ch] = hpPrevX
        voiceLPState[ch] = lpY
        let chRMS = sqrt(sumSq / Float(max(n, 1)))
        let chVoiceRMS = sqrt(voiceSq / Float(max(n, 1)))
        renderRMS[ch] = chRMS
        renderVoiceRMS[ch] = chVoiceRMS

        let blockSeconds = Float(max(n, 1)) / sr
        let chDB = 20 * log10(max(chRMS, 1e-6))
        let chVoiceDB = 20 * log10(max(chVoiceRMS, 1e-6))
        let isSpeechLike: Float = (chVoiceDB > -52 && (chVoiceDB - chDB) > -4.5) ? 1 : 0
        let scCoeff = 1 - exp(-blockSeconds / (isSpeechLike > channelSpeechScore[ch] ? 0.03 : 0.30))
        channelSpeechScore[ch] += (isSpeechLike - channelSpeechScore[ch]) * scCoeff

        let stableOn = stableAudioEnabled.load(ordering: .relaxed)
        if ch == 0 {
            if stableOn {
                var speechSq: Float = 0
                var bedSq: Float = 0
                var maxSpeechScore: Float = 0
                for c in 0 ..< channelCount {
                    let r = renderRMS[c]
                    let sc = channelSpeechScore[c]
                    maxSpeechScore = max(maxSpeechScore, sc)
                    if sc > 0.35 {
                        speechSq += r * r
                    } else {
                        bedSq += r * r
                    }
                }
                stableSpeechActive.store(maxSpeechScore.bitPattern, ordering: .relaxed)
                let speechDB = 10 * log10(max(speechSq, 1e-12))
                let bedDB = 10 * log10(max(bedSq, 1e-12))

                if maxSpeechScore > 0.35 && speechDB > -52 {
                    let prevSpeech = Float(bitPattern: stableSpeechLevelDB.load(ordering: .relaxed))
                    let lvlCoeff = 1 - exp(-blockSeconds / 0.45)
                    let nextSpeech = prevSpeech + (speechDB - prevSpeech) * lvlCoeff
                    stableSpeechLevelDB.store(nextSpeech.bitPattern, ordering: .relaxed)
                    let speechGainDB = max(-6, min(9, -24 - nextSpeech))
                    stableTargetGain.store(pow(10, speechGainDB / 20).bitPattern, ordering: .relaxed)
                } else {
                    let prevEnv = Float(bitPattern: stableEnvelopeDB.load(ordering: .relaxed))
                    let coeff = 1 - exp(-blockSeconds / (bedDB > prevEnv ? 0.03 : 0.40))
                    let env = prevEnv + (bedDB - prevEnv) * coeff
                    stableEnvelopeDB.store(env.bitPattern, ordering: .relaxed)
                    let targetDB: Float
                    if env <= -60 {
                        targetDB = 0
                    } else if env <= -20 {
                        let gate = min(1, max(0, (env + 60) / 10))
                        targetDB = min(9, max(-15, -24 - env)) * gate
                    } else {
                        targetDB = max(-15, -4 - (env + 20) * (2.0 / 3.0))
                    }
                    stableTargetGain.store(pow(10, targetDB / 20).bitPattern, ordering: .relaxed)
                }
            } else {
                stableEnvelopeDB.store(Float(-60).bitPattern, ordering: .relaxed)
                stableSpeechActive.store(Float(0).bitPattern, ordering: .relaxed)
                stableSpeechLevelDB.store(Float(-27).bitPattern, ordering: .relaxed)
                stableTargetGain.store(Float(1).bitPattern, ordering: .relaxed)
            }
        }
        let targetStable: Float
        if stableOn {
            let speechActive = Float(bitPattern: stableSpeechActive.load(ordering: .relaxed))
            let baseGain = Float(bitPattern: stableTargetGain.load(ordering: .relaxed))
            if speechActive > 0.35 && channelSpeechScore[ch] <= 0.35 {
                // Non-speech object/bed ducks under active speech instead of ducking dialogue.
                let speechLevel = Float(bitPattern: stableSpeechLevelDB.load(ordering: .relaxed))
                let excess = max(0, chDB - (speechLevel + 3))
                let duckDB = -min(9, excess) * speechActive
                targetStable = pow(10, duckDB / 20)
            } else {
                targetStable = baseGain
            }
        } else {
            targetStable = 1
        }
        let startStable = currentStableGain[ch]
        if stableOn || abs(startStable - 1) > 0.0001 || abs(targetStable - 1) > 0.0001 {
            let stableStep = (targetStable - startStable) / Float(max(n, 1))
            var sg = startStable
            let knee: Float = 0.70795
            let ceiling: Float = 0.89125
            let range = ceiling - knee
            for i in 0 ..< n {
                sg += stableStep
                let scaled = out[i] * sg
                let ax = abs(scaled)
                if ax > knee {
                    let excess = ax - knee
                    let limited = knee + range * (excess / (excess + range))
                    out[i] = scaled >= 0 ? limited : -limited
                } else {
                    out[i] = scaled
                }
            }
            currentStableGain[ch] = targetStable
        }

        // Mono generator, but copy into any further buffers the node asked for.
        for extra in buffers.dropFirst() {
            guard let dst = extra.mData else { continue }
            memcpy(dst, out, n * MemoryLayout<Float>.size)
        }
        peak[ch] = max(peak[ch], localPeak)

        if ch == 0 {
            playhead.store(max(start, min(sceneFrame(forOutput: frame + n, speed: speed, start: start), total)), ordering: .relaxed)
            renderedFrames.add(n, ordering: .relaxed)
            if missing { underruns.add(1, ordering: .relaxed) }
        }
        isSilence.pointee = false
        return noErr
    }
}

// MARK: - Streaming

/// Keeps the segments around the playhead decoded into the audio's slots:
/// one behind (a short back-seek stays instant) and `lookahead` ahead.
/// Fetches in playback order, one segment at a time, off the main actor. A
/// segment the server hasn't decoded yet is decoded on request, so the first
/// fetch after a long seek takes a second or two.
///
/// With everything it needs decoded, a source that reaches its sound over a
/// network (`FilmStreamingAudioSource`) is asked to fetch further ahead, as
/// bytes: a compressed segment is a tenth of its decoded size, so a minute
/// or two of film waits in memory for the price of a few slots, and a link
/// that drops for a tunnel or a handover doesn't reach the sound.
// Synchronization.Atomic; the package floor stays at macOS 14.
@available(macOS 15.0, iOS 18.0, tvOS 26.0, *)
public final class AtmosSegmentStreamer: Sendable {
    private enum SegmentLoad: Sendable {
        case loaded(Int, FilmAudioSegment, Int)
        case failed(Int, String)
        case cancelled
    }

    public let audio: AtmosObjectAudio
    let client: any FilmAudioSource
    let scene: AtmosScene
    let groups: [[Int]]
    let segmentCount: Int
    /// Segments kept ahead of the playhead, and whether the one behind is
    /// kept too: as many as the slots allow with one spare for the refill.
    let lookahead: Int
    let keepsBehind: Bool
    /// Concurrent reads keep a slow source ahead of playback without making
    /// decoded PCM an unbounded queue. Large multichannel segments reduce
    /// this to one so transient decoder buffers stay within the same budget
    /// as the resident slots.
    let concurrentLoads: Int
    public let fetched = Atomic<Int>(0)
    public let failures = Atomic<Int>(0)
    /// Channels left silent because a segment's decode ran past its
    /// deadline (a device too slow for the scene), in total.
    public let droppedChannels = Atomic<Int>(0)
    /// Audible channels the server left out to fit the link's budget, in total.
    public let omittedChannels = Atomic<Int>(0)
    /// Segments fetched ahead of the decode, in total.
    public let prefetched = Atomic<Int>(0)
    /// How long the last segment took to fetch and decode, in milliseconds.
    public let lastLoadMilliseconds = Atomic<Int>(0)
    /// Where the next fetches should centre; the transport moves it on seek
    /// before playback (and so the playhead) gets there.
    let focusFrame = Atomic<Int>(0)
    private let tracks = Mutex<[Int: [Int: AtmosElementTrack]]>([:])
    private let logger = DebugLogger(subsystem: "com.illixion.hypnos", category: "AtmosAudio")

    /// How far past the decoded slots the bytes are fetched, in segments.
    static let prefetchDepth = 8

    public init(audio: AtmosObjectAudio, client: any FilmAudioSource, scene: AtmosScene) {
        self.audio = audio
        self.client = client
        self.scene = scene
        groups = scene.groups
        segmentCount = scene.segmentCount
        let slots = audio.slots.count
        keepsBehind = slots >= 5
        lookahead = max(1, slots - (keepsBehind ? 3 : 2))
        let decodedSegmentBytes = scene.segmentFrames * scene.elements.count * MemoryLayout<Float>.size
        concurrentLoads = max(1, min(2, (64 << 20) / max(decodedSegmentBytes, 1)))
    }

    public func track(segment: Int, element: Int) -> AtmosElementTrack? {
        tracks.withLock { $0[segment]?[element] }
    }

    public func focus(on frame: Int) {
        focusFrame.store(frame, ordering: .relaxed)
    }

    public func run() async {
        var seenUnderruns = audio.underruns.load(ordering: .relaxed)
        let streaming = client as? any FilmStreamingAudioSource
        while !Task.isCancelled {
            let playing = audio.playing.load(ordering: .relaxed)
            let underruns = audio.underruns.load(ordering: .relaxed)
            if underruns > seenUnderruns {
                seenUnderruns = underruns
                if playing { streaming?.audioPlaybackStalled(of: scene) }
            }
            let frame = playing ? audio.playhead.load(ordering: .relaxed) : focusFrame.load(ordering: .relaxed)
            let current = min(frame / audio.segmentFrames, segmentCount - 1)
            let wanted = Array(max(0, current - (keepsBehind ? 1 : 0)) ... min(segmentCount - 1, current + lookahead))
            // Nearest first: the playhead's segment, then ahead, then the one behind.
            let order = wanted.sorted { abs($0 - current) + ($0 < current ? 10 : 0) < abs($1 - current) + ($1 < current ? 10 : 0) }
            let missing = order.filter { !audio.isResident($0) }
            if !missing.isEmpty {
                let batch = Array(missing.prefix(concurrentLoads))
                var failed = false
                await withTaskGroup(of: SegmentLoad.self) { group in
                    for segment in batch {
                        let segmentDeadline = playing ? deadline(for: segment, playhead: frame) : nil
                        group.addTask {
                            let started = ContinuousClock.now
                            do {
                                let content = try await self.client.audioSegment(segment, of: self.scene, deadline: segmentDeadline)
                                let elapsed = Self.elapsedMilliseconds(since: started)
                                return .loaded(segment, content, elapsed)
                            } catch {
                                if Task.isCancelled { return .cancelled }
                                return .failed(segment, error.localizedDescription)
                            }
                        }
                    }
                    for await result in group {
                        switch result {
                        case let .loaded(segment, content, elapsed):
                            lastLoadMilliseconds.store(elapsed, ordering: .relaxed)
                            let latestFrame = audio.playing.load(ordering: .relaxed)
                                ? audio.playhead.load(ordering: .relaxed) : focusFrame.load(ordering: .relaxed)
                            let latest = wantedSegments(at: latestFrame)
                            guard latest.contains(segment) else { continue }
                            install(content, as: segment, keeping: Set(latest))
                            fetched.add(1, ordering: .relaxed)
                        case let .failed(segment, message):
                            failed = true
                            failures.add(1, ordering: .relaxed)
                            logger.error("Segment \(segment) failed: \(message, privacy: .public)")
                        case .cancelled:
                            break
                        }
                    }
                }
                if Task.isCancelled { return }
                if failed { try? await Task.sleep(for: .seconds(1)) }
            } else if let streaming {
                let first = current + lookahead + 1
                let last = min(segmentCount - 1, current + lookahead + Self.prefetchDepth)
                // What the playhead has moved past, or a seek has left behind, is no use.
                streaming.discardPrefetchedAudio(outside: max(0, current - 1) ... last)
                if first <= last, await streaming.prefetchAudio(Array(first ... last), of: scene) {
                    prefetched.add(1, ordering: .relaxed)
                } else {
                    // Nothing more to fetch, or the link says no: look again shortly.
                    try? await Task.sleep(for: .milliseconds(first <= last ? 250 : 100))
                }
            } else {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// When a segment has to be ready while playing: shortly before it
    /// starts, but never less than a second away, so the segment under the
    /// playhead (already late) still gets most of its channels back fast.
    private func deadline(for segment: Int, playhead: Int) -> ContinuousClock.Instant {
        // Wall seconds: at twice the speed a segment is due in half the time.
        let untilStart = Double(segment * audio.segmentFrames - playhead) / audio.sampleRate / max(audio.speed, 0.1)
        return .now + .seconds(max(1, untilStart - 0.5))
    }

    private func wantedSegments(at frame: Int) -> [Int] {
        let current = min(frame / audio.segmentFrames, segmentCount - 1)
        return Array(max(0, current - (keepsBehind ? 1 : 0)) ... min(segmentCount - 1, current + lookahead))
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    private func install(_ content: FilmAudioSegment, as segment: Int, keeping wanted: Set<Int>) {
        if content.omittedChannels > 0 {
            omittedChannels.add(content.omittedChannels, ordering: .relaxed)
        }
        if content.droppedChannels > 0 {
            droppedChannels.add(content.droppedChannels, ordering: .relaxed)
            logger.error("Segment \(segment): \(content.droppedChannels) quiet channel(s) left silent to meet the deadline")
        }
        let events = content.events
        let decoded = Array(zip(groups, content.buffers))
        guard let slot = audio.slots.first(where: { !wanted.contains($0.segment.load(ordering: .acquiring)) }) else { return }

        slot.segment.store(-1, ordering: .releasing)
        let stride = audio.channelCount
        let capacity = audio.segmentFrames
        for (channels, buffer) in decoded {
            guard let planes = buffer.floatChannelData else { continue }
            let frames = min(Int(buffer.frameLength), capacity)
            for (k, channel) in channels.enumerated() where k < Int(buffer.format.channelCount) {
                let source = planes[k]
                for f in 0 ..< frames {
                    let v = max(-1, min(source[f], 32767.0 / 32768.0))
                    slot.samples[f * stride + channel] = Int16(v * 32768)
                }
                for f in frames ..< capacity { slot.samples[f * stride + channel] = 0 }
            }
        }
        let byElement = Dictionary(grouping: events, by: \.id).mapValues { AtmosElementTrack(events: $0) }
        tracks.withLock { all in
            all = all.filter { wanted.contains($0.key) }
            all[segment] = byElement
        }
        slot.segment.store(segment, ordering: .releasing)
    }
}

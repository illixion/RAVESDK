/*
 RAVEMedia - real-time Stable Audio dynamics compressor / leveller.

 Brings quiet dialogue up and tames loud passages without needing a separate
 pre-decoded rendition: used on any non-remuxed, mono, stereo, HLS, or
 object-audio stream when Stable Audio is on and no pre-levelled `(Stable)`
 track is already playing.

 Zero-allocation and lock-free on the audio thread.
 */

import Foundation
import os

public nonisolated final class StableAudioCompressor: @unchecked Sendable {
    private static let ceilingLinear: Float = 0.89125 // -1 dBFS
    private static let kneeLinear: Float = 0.70795    // -3 dBFS
    private static let noiseFloorDB: Float = -60
    private static let targetDB: Float = -24
    private static let compressThresholdDB: Float = -20
    private static let maxBoostDB: Float = 9
    private static let maxCutDB: Float = -15

    private let enabledLock = OSAllocatedUnfairLock(initialState: false)
    private var cachedEnabled = false

    private var sampleRate: Double = 48_000
    private var channelCount: Int = 2
    private var blockFrames: Int = 480
    private var attackCoeff: Float = 0.28
    private var releaseCoeff: Float = 0.025

    // Audio-thread state.
    private var envelopeDB: Float = -60
    private var currentGain: Float = 1
    private var currentWet: Float = 0

    public init(sampleRate: Double = EQSettings.displaySampleRate, channelCount: Int = 2) {
        configure(sampleRate: sampleRate, channelCount: channelCount)
    }

    public func setEnabled(_ enabled: Bool) {
        enabledLock.withLock { $0 = enabled }
    }

    /// Sets the stream format and resets envelope state. Call off the audio thread
    /// (e.g. from `prepare`) or before processing starts.
    public func configure(sampleRate: Double, channelCount: Int) {
        let rate = max(8000, sampleRate)
        self.sampleRate = rate
        self.channelCount = max(1, channelCount)
        self.blockFrames = max(1, Int((rate / 100.0).rounded()))
        let blockSeconds = Float(blockFrames) / Float(rate)
        self.attackCoeff = 1 - exp(-blockSeconds / 0.03)
        self.releaseCoeff = 1 - exp(-blockSeconds / 0.40)
        self.envelopeDB = Self.noiseFloorDB
        self.currentGain = 1
        self.currentWet = enabledLock.withLock { $0 } ? 1 : 0
    }

    /// Processes interleaved Float32 samples in place (`frames * channels` floats).
    public func processInterleaved(_ samples: UnsafeMutablePointer<Float>, channels: Int, frames: Int) {
        guard channels > 0, frames > 0 else { return }
        pollEnabled()
        let targetWet: Float = cachedEnabled ? 1 : 0
        if !cachedEnabled && currentWet <= 0.0001 {
            currentWet = 0
            currentGain = 1
            envelopeDB = Self.noiseFloorDB
            return
        }

        var start = 0
        while start < frames {
            let n = min(blockFrames, frames - start)
            var sumSq: Float = 0
            let base = start * channels
            let count = n * channels
            for idx in 0 ..< count {
                let s = samples[base + idx]
                sumSq += s * s
            }
            let targetGain = nextTargetGain(meanSquare: sumSq / Float(count))
            let gainStep = (targetGain - currentGain) / Float(n)
            let wetStep = (targetWet - currentWet) / Float(n)
            var g = currentGain
            var w = currentWet
            for i in 0 ..< n {
                g += gainStep
                w += wetStep
                let effective = 1 + w * (g - 1)
                let row = (start + i) * channels
                for c in 0 ..< channels {
                    let scaled = samples[row + c] * effective
                    samples[row + c] = w > 0.0001 ? Self.softLimit(scaled) : scaled
                }
            }
            currentGain = targetGain
            currentWet = targetWet
            start += n
        }
    }

    /// Processes planar Float32 buffers in place.
    public func processPlanar(_ channels: [UnsafeMutablePointer<Float>], frames: Int) {
        channels.withUnsafeBufferPointer { processPlanar($0, frames: frames) }
    }

    /// Processes planar Float32 buffers in place without allocating.
    public func processPlanar(_ channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frames: Int) {
        let chCount = channels.count
        guard chCount > 0, frames > 0 else { return }
        pollEnabled()
        let targetWet: Float = cachedEnabled ? 1 : 0
        if !cachedEnabled && currentWet <= 0.0001 {
            currentWet = 0
            currentGain = 1
            envelopeDB = Self.noiseFloorDB
            return
        }

        var start = 0
        while start < frames {
            let n = min(blockFrames, frames - start)
            var sumSq: Float = 0
            for c in 0 ..< chCount {
                let ptr = channels[c] + start
                for i in 0 ..< n {
                    let s = ptr[i]
                    sumSq += s * s
                }
            }
            let targetGain = nextTargetGain(meanSquare: sumSq / Float(n * chCount))
            let gainStep = (targetGain - currentGain) / Float(n)
            let wetStep = (targetWet - currentWet) / Float(n)
            var g = currentGain
            var w = currentWet
            for i in 0 ..< n {
                g += gainStep
                w += wetStep
                let effective = 1 + w * (g - 1)
                let sampleIndex = start + i
                for c in 0 ..< chCount {
                    let scaled = channels[c][sampleIndex] * effective
                    channels[c][sampleIndex] = w > 0.0001 ? Self.softLimit(scaled) : scaled
                }
            }
            currentGain = targetGain
            currentWet = targetWet
            start += n
        }
    }

    private func pollEnabled() {
        if let value = enabledLock.withLockIfAvailable({ $0 }) {
            cachedEnabled = value
        }
    }

    private func nextTargetGain(meanSquare: Float) -> Float {
        let rmsDB = 10 * log10(max(meanSquare, 1e-12))
        let coeff = rmsDB > envelopeDB ? attackCoeff : releaseCoeff
        envelopeDB += (rmsDB - envelopeDB) * coeff

        let targetGainDB: Float
        if envelopeDB <= Self.noiseFloorDB {
            targetGainDB = 0
        } else if envelopeDB <= Self.compressThresholdDB {
            // Smoothly fade in boost from -60 to -50 dBFS so room tone isn't pumped.
            let gate = min(1, max(0, (envelopeDB - Self.noiseFloorDB) / 10))
            let rawBoost = Self.targetDB - envelopeDB
            targetGainDB = min(Self.maxBoostDB, max(Self.maxCutDB, rawBoost)) * gate
        } else {
            // 3:1 compression above -20 dBFS on top of the -4 dB level at -20 dBFS.
            let over = envelopeDB - Self.compressThresholdDB
            let rawCut = (Self.targetDB - Self.compressThresholdDB) - over * (2.0 / 3.0)
            targetGainDB = max(Self.maxCutDB, rawCut)
        }
        return pow(10, targetGainDB / 20)
    }

    @inline(__always)
    private static func softLimit(_ x: Float) -> Float {
        let ax = abs(x)
        guard ax > kneeLinear else { return x }
        let excess = ax - kneeLinear
        let range = ceilingLinear - kneeLinear
        let limited = kneeLinear + range * (excess / (excess + range))
        return x >= 0 ? limited : -limited
    }
}

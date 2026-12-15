/*
 RAVEMedia - Core ML + vDSP lookahead speech separator for Stable Audio.

 Replaces wideband dynamics compression when the DeepFilterNet3 Core ML model
 is installed:
 1. Computes 48 kHz STFT (N = 960, hop = 480, Vorbis window) via `vDSP_DFT_zop`.
 2. Runs DeepFilterNet3-Stream-T100 (100-frame / 1.0 s chunks, stateful GRU/conv
    context) on the Apple Neural Engine / GPU to obtain ERB speech masks,
    5-tap complex deep-filter coefficients, and per-frame local SNR (`lsnr`).
 3. Splits the dialogue channels losslessly into a speech stem S and a residual
    bed B (S + B == X), then re-mixes with loudness levelling on S and
    speech-triggered attenuation on B so dialogue stays clear without pumping
    or ducking the whole mix.

 It is a stream: `push` takes audio in pieces of any size and returns what is
 finished, about one second (one model chunk) behind; `finish` returns the
 rest. The STFT's overlap-add, the model's recurrent state and the gain
 envelopes all carry from one piece to the next, so where the caller's
 pieces meet is inaudible. (Running each piece on its own, as the stream path
 did with one decoded packet at a time, faded every piece in from silence over
 its first 10 ms and fed the model a second of padding per packet: a crackle
 at the packet rate, ~31 Hz for 5.1 AC-3.)

 Which channels hold dialogue: with a centre channel (5.1, 7.1) only the
 centre is analysed and split, and every other channel is bed. A mask worked
 out from a downmix and applied to the left, right and surround channels,
 which carry ambience rather than the voice, modulates that ambience with
 the voice's harmonics. Without a centre (mono, stereo) the channels' mean is
 analysed and every channel is split. An LFE channel is always bed.

 Four things this got wrong at first, each heard as crackling or pumping
 under a talker over room tone (2026-12-16), each measured on speech over
 office noise and now held by `SpeechSeparatorStreamTests`:
 - Each 10 ms hop ramped the gain to the raw target while its envelope moved
   only part of the way, so the next hop started lower: a gain step every hop
   (up to ~1.3x) while the level moved. The crackle itself.
 - Core ML pads the outputs' rows (`readMultiArrayAsFloats`): read as packed,
   the deep filter's coefficients were scrambled and the SNR read 0 dB.
 - The model's two frames of lookahead weren't fed (`featureLookahead`), so
   every mask landed 20 ms late.
 - The band mask over the deep filter's bins was blended in; it carries
   nothing there.

 Runs off the audio thread (in `EQStreamEngine`'s lookahead worker or
 `MatroskaRemux` segment decode).
 */

import Accelerate
import AVFoundation
import CoreML
import Foundation

public nonisolated final class SpeechSeparator: @unchecked Sendable {
    public static let sampleRate: Double = 48_000
    public static let fftSize: Int = 960
    public static let hopSize: Int = 480
    public static let numBins: Int = fftSize / 2 + 1 // 481
    public static let framesPerChunk: Int = 100      // 1.0 s at 48 kHz
    public static let nbERB: Int = 32
    public static let nbDF: Int = 96
    public static let dfOrder: Int = 5

    /// How far `push` returns audio behind what it was given, at most:
    /// one model chunk, its overlap and the deep filter's two frames of lookahead.
    public static let latencyFrames: Int = (framesPerChunk + 3) * hopSize

    /// Which channels are the centre and the LFE (indices into the planar channels).
    public struct ChannelRoles: Sendable, Equatable {
        public var center: Int?
        public var lfe: Int?

        public init(center: Int? = nil, lfe: Int? = nil) {
            self.center = center
            self.lfe = lfe
        }

        /// Read from a buffer's channel layout; none when it has no layout or names no centre or LFE.
        public init(layout: AVAudioChannelLayout?, channelCount: Int) {
            self.init()
            guard let layout else { return }
            let labels = Self.labels(of: layout.layout)
            guard labels.count == channelCount else { return }
            center = labels.firstIndex(of: kAudioChannelLabel_Center)
            lfe = labels.firstIndex { $0 == kAudioChannelLabel_LFEScreen || $0 == kAudioChannelLabel_LFE2 }
        }

        /// ALAC's channel order (what `MatroskaRemux` decodes to): the centre first from three
        /// channels on (C L R …), the LFE last of 6, 7 and 8 (… Ls Rs LFE, … Cs LFE, … Rs LFE).
        public static func alac(channelCount: Int) -> ChannelRoles {
            ChannelRoles(center: channelCount >= 3 ? 0 : nil, lfe: channelCount >= 6 ? channelCount - 1 : nil)
        }

        private static func labels(of layout: UnsafePointer<AudioChannelLayout>) -> [AudioChannelLabel] {
            let tag = layout.pointee.mChannelLayoutTag
            let described = descriptions(of: layout)
            if tag == kAudioChannelLayoutTag_UseChannelDescriptions || !described.isEmpty { return described }
            let bitmap = tag == kAudioChannelLayoutTag_UseChannelBitmap
            let property = bitmap ? kAudioFormatProperty_ChannelLayoutForBitmap : kAudioFormatProperty_ChannelLayoutForTag
            var specifier: UInt32 = bitmap ? layout.pointee.mChannelBitmap.rawValue : tag
            let specifierSize = UInt32(MemoryLayout<UInt32>.size)
            var size: UInt32 = 0
            guard AudioFormatGetPropertyInfo(property, specifierSize, &specifier, &size) == noErr,
                  Int(size) >= MemoryLayout<AudioChannelLayout>.size else { return [] }
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioChannelLayout>.alignment)
            defer { raw.deallocate() }
            guard AudioFormatGetProperty(property, specifierSize, &specifier, &size, raw) == noErr else { return [] }
            // The expansion lists the channels, whatever tag it keeps.
            return descriptions(of: UnsafePointer(raw.assumingMemoryBound(to: AudioChannelLayout.self)))
        }

        private static func descriptions(of layout: UnsafePointer<AudioChannelLayout>) -> [AudioChannelLabel] {
            let count = Int(layout.pointee.mNumberChannelDescriptions)
            guard count > 0, let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions) else { return [] }
            let first = (UnsafeRawPointer(layout) + offset).assumingMemoryBound(to: AudioChannelDescription.self)
            return UnsafeBufferPointer(start: first, count: count).map(\.mChannelLabel)
        }
    }

    private static let erbWidths: [Int] = [
        2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 5, 5, 7,
        7, 8, 10, 12, 13, 15, 18, 20, 24, 28, 31, 37, 42, 50, 56, 67,
    ]
    private static let wnorm: Float = 1.0 / Float(fftSize)
    private static let normAlpha: Float = 0.99

    private static let ceilingLinear: Float = 0.89125 // -1 dBFS
    private static let kneeLinear: Float = 0.70795    // -3 dBFS

    /// Input a block needs: 100 frames plus the last frame's second half and the
    /// deep filter's two frames of lookahead.
    private static let blockInput = (framesPerChunk + 3) * hopSize
    /// Output a block finishes.
    private static let blockOutput = framesPerChunk * hopSize

    private let model: MLModel
    private let dftForward: vDSP_DFT_Setup
    private let dftInverse: vDSP_DFT_Setup
    private let window: [Float]

    // Normalization states (carried across chunks).
    private var erbNormState: [Float]
    private var unitNormState: [Float]

    // Core ML recurrent/convolutional states.
    private var erbCtx: MLMultiArray
    private var specCtx: MLMultiArray
    private var c0Ctx: MLMultiArray
    private var hEnc: MLMultiArray
    private var hErb: MLMultiArray
    private var hDF: MLMultiArray

    // Gain envelopes (carried across chunks).
    private var speechActivityEnv: Float = 0
    private var speechLevelDB: Float = -27
    private var heardSpeech: Bool = false
    private var speechGainEnv: Float = 1
    private var bedGainEnv: Float = 1

    // The stream (`begin` sets it up).
    private var channelCount = 0
    private var bedDuckMaxDB: Float = 10
    /// The channels split into speech and bed; the rest are bed only.
    private var splitChannels: [Int] = []
    /// The channels whose mean the model hears.
    private var analysisChannels: [Int] = []
    /// Not yet finished input; `input[c][0]` is stream sample `inputBase`.
    private var input: [[Float]] = []
    private var inputBase = 0
    private var totalIn = 0
    private var totalOut = 0
    /// Per split channel, the speech overlap-add the next block's first hop continues.
    private var speechCarry: [[Float]] = []
    /// The analysis spectra of the two frames before the block, for the deep filter's taps.
    private var pastRe: [Float]
    private var pastIm: [Float]
    /// Tests: each block's band mask [frames x 32] and SNR [frames], as the model gave them.
    var analysisTap: ((_ erbMask: [Float], _ lsnr: [Float]) -> Void)?
    /// Tests: each hop's gains, (speech from, speech to, bed from, bed to).
    var hopGainTap: ((Float, Float, Float, Float) -> Void)?

    /// Frames the model's convolutions look ahead (`conv_lookahead` in its metadata). The
    /// stateful export doesn't shift its input for them as DeepFilterNet's own `pad_feat`
    /// does, so fed frame t at row t its mask and coefficients came out for frame t - 2
    /// (measured: the mask matched the true speech share best two frames back).
    private static let featureLookahead = 2

    /// Initializes a separator from a compiled `.mlmodelc` URL.
    public init(compiledModelURL: URL) throws {
        let config = MLModelConfiguration()
        config.computeUnits = .all
        self.model = try MLModel(contentsOf: compiledModelURL, configuration: config)

        guard let fwd = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(Self.fftSize), .FORWARD),
              let inv = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(Self.fftSize), .INVERSE) else {
            throw NSError(
                domain: "SpeechSeparator",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create vDSP DFT setup for N=\(Self.fftSize)"]
            )
        }
        self.dftForward = fwd
        self.dftInverse = inv

        // Vorbis window: sin(pi/2 * sin^2(pi*(n+0.5)/N)). Analysis and synthesis both use
        // it; w[n]^2 + w[n + N/2]^2 == 1, so at hop N/2 the overlap-add rebuilds the input.
        var win = [Float](repeating: 0, count: Self.fftSize)
        for n in 0 ..< Self.fftSize {
            let s = sin(Double.pi * (Double(n) + 0.5) / Double(Self.fftSize))
            win[n] = Float(sin((Double.pi / 2.0) * s * s))
        }
        self.window = win

        self.erbNormState = Self.initialERBNormState()
        self.unitNormState = Self.initialUnitNormState()

        self.erbCtx = try Self.zeroArray([1, 1, 2, 32])
        self.specCtx = try Self.zeroArray([1, 2, 2, 96])
        self.c0Ctx = try Self.zeroArray([1, 64, 4, 96])
        self.hEnc = try Self.zeroArray([1, 1, 256])
        self.hErb = try Self.zeroArray([2, 1, 256])
        self.hDF = try Self.zeroArray([2, 1, 256])

        self.pastRe = [Float](repeating: 0, count: 2 * Self.numBins)
        self.pastIm = [Float](repeating: 0, count: 2 * Self.numBins)
    }

    deinit {
        vDSP_DFT_DestroySetup(dftForward)
        vDSP_DFT_DestroySetup(dftInverse)
    }

    /// Resets recurrent and envelope states and drops the stream (call on seek or track switch).
    public func reset() {
        erbNormState = Self.initialERBNormState()
        unitNormState = Self.initialUnitNormState()
        Self.zeroFill(erbCtx)
        Self.zeroFill(specCtx)
        Self.zeroFill(c0Ctx)
        Self.zeroFill(hEnc)
        Self.zeroFill(hErb)
        Self.zeroFill(hDF)
        speechActivityEnv = 0
        speechLevelDB = -27
        heardSpeech = false
        speechGainEnv = 1
        bedGainEnv = 1
        channelCount = 0
        input = []
        speechCarry = []
        totalIn = 0
        totalOut = 0
        inputBase = 0
    }

    // MARK: - Whole buffers

    /// Processes planar 48 kHz Float32 audio in place, as one stream from a fresh state.
    public func processPlanar(
        _ channels: inout [[Float]],
        roles: ChannelRoles = ChannelRoles(),
        bedDuckMaxDB: Float = 10
    ) throws {
        let chCount = channels.count
        guard chCount > 0, let frameCount = channels.first?.count, frameCount > 0,
              channels.allSatisfy({ $0.count == frameCount }) else { return }
        begin(channelCount: chCount, roles: roles, bedDuckMaxDB: bedDuckMaxDB)
        var out = try push(channels)
        let tail = try finish()
        for c in 0 ..< chCount { out[c] += tail[c] }
        guard out[0].count == frameCount else { return }
        channels = out
    }

    // MARK: - Streaming

    /// Starts a new stream from a fresh state.
    public func begin(channelCount: Int, roles: ChannelRoles, bedDuckMaxDB: Float = 10) {
        reset()
        let count = max(1, channelCount)
        self.channelCount = count
        self.bedDuckMaxDB = bedDuckMaxDB
        let lfe = roles.lfe.flatMap { (0 ..< count).contains($0) ? $0 : nil }
        let voiced = (0 ..< count).filter { $0 != lfe }
        if let center = roles.center, center != lfe, (0 ..< count).contains(center), voiced.count >= 3 {
            splitChannels = [center]
        } else {
            splitChannels = voiced.isEmpty ? Array(0 ..< count) : voiced
        }
        analysisChannels = splitChannels
        // One hop of silence ahead of the first sample, so the first frame's second half
        // lands on it and every real sample gets both of its overlapping frames.
        input = Array(repeating: [Float](repeating: 0, count: Self.hopSize), count: count)
        inputBase = -Self.hopSize
        speechCarry = Array(repeating: [Float](repeating: 0, count: Self.hopSize), count: splitChannels.count)
        for i in pastRe.indices { pastRe[i] = 0; pastIm[i] = 0 }
    }

    /// Takes the next piece of the stream (planar, `channelCount` channels, any length) and
    /// returns the output that is now finished, which continues exactly where the last ended.
    public func push(_ chunk: [[Float]]) throws -> [[Float]] {
        guard channelCount > 0, chunk.count == channelCount else {
            throw NSError(domain: "SpeechSeparator", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "push without begin, or with another channel count"])
        }
        let frames = chunk[0].count
        for c in 0 ..< channelCount { input[c].append(contentsOf: chunk[c].prefix(frames)) }
        totalIn += frames
        var out = Array(repeating: [Float](), count: channelCount)
        while input[0].count >= Self.blockInput {
            try processBlock(into: &out)
        }
        return out
    }

    /// Ends the stream: returns the rest of the output, padding the input with silence.
    public func finish() throws -> [[Float]] {
        guard channelCount > 0 else { return [] }
        var out = Array(repeating: [Float](), count: channelCount)
        while totalOut < totalIn {
            let missing = Self.blockInput - input[0].count
            if missing > 0 {
                for c in 0 ..< channelCount { input[c].append(contentsOf: repeatElement(0, count: missing)) }
            }
            try processBlock(into: &out)
        }
        channelCount = 0
        input = []
        return out
    }

    /// The input given since the last finished output, unprocessed (for a caller giving up
    /// on the model mid-stream, so nothing goes missing). Ends the stream.
    public func drainUnprocessed() -> [[Float]] {
        guard channelCount > 0 else { return [] }
        let from = max(0, totalOut - inputBase)
        let to = max(from, min(input[0].count, totalIn - inputBase))
        let out = input.map { Array($0[from ..< to]) }
        channelCount = 0
        input = []
        return out
    }

    /// One model chunk: 100 frames from the front of `input`, finishing its first
    /// `blockOutput` samples.
    private func processBlock(into out: inout [[Float]]) throws {
        let hop = Self.hopSize
        let bins = Self.numBins
        let frames = Self.framesPerChunk
        let analysedFrames = frames + 2 // the deep filter looks two frames ahead

        var realIn = [Float](repeating: 0, count: Self.fftSize)
        var imagIn = [Float](repeating: 0, count: Self.fftSize)
        var realOut = [Float](repeating: 0, count: Self.fftSize)
        var imagOut = [Float](repeating: 0, count: Self.fftSize)

        // 1. Forward STFT of what the model hears, and its features.
        let featERB = try Self.zeroArray([1, 1, frames, Self.nbERB])
        let featSpec = try Self.zeroArray([1, 2, frames, Self.nbDF])
        var specRe = [Float](repeating: 0, count: analysedFrames * bins)
        var specIm = [Float](repeating: 0, count: analysedFrames * bins)
        let inv = 1 / Float(analysisChannels.count)
        for t in 0 ..< analysedFrames {
            let offset = t * hop
            for n in 0 ..< Self.fftSize {
                var s: Float = 0
                for c in analysisChannels { s += input[c][offset + n] }
                realIn[n] = s * inv * window[n]
                imagIn[n] = 0
            }
            vDSP_DFT_Execute(dftForward, &realIn, &imagIn, &realOut, &imagOut)
            let base = t * bins
            for k in 0 ..< bins {
                specRe[base + k] = realOut[k]
                specIm[base + k] = imagOut[k]
            }
            // The model looks `featureLookahead` frames ahead: its row r is the frame its
            // features came from minus that, so row t is fed frame t + lookahead's features.
            let row = t - Self.featureLookahead
            if row >= 0, row < frames {
                extractFeatures(frameIndex: row, specRe: realOut, specIm: imagOut, featERB: featERB, featSpec: featSpec)
            }
        }

        // 2. Run Core ML DeepFilterNet3 chunk.
        let inputs = try MLDictionaryFeatureProvider(dictionary: [
            "feat_erb": MLFeatureValue(multiArray: featERB),
            "feat_spec": MLFeatureValue(multiArray: featSpec),
            "erb_ctx": MLFeatureValue(multiArray: erbCtx),
            "spec_ctx": MLFeatureValue(multiArray: specCtx),
            "c0_ctx": MLFeatureValue(multiArray: c0Ctx),
            "h_enc": MLFeatureValue(multiArray: hEnc),
            "h_erb": MLFeatureValue(multiArray: hErb),
            "h_df": MLFeatureValue(multiArray: hDF),
        ])
        let outputs = try model.prediction(from: inputs)
        updateStates(from: outputs)

        guard let maskArray = outputs.featureValue(for: "mask")?.multiArrayValue,
              let coefsArray = outputs.featureValue(for: "coefs")?.multiArrayValue,
              let lsnrArray = outputs.featureValue(for: "lsnr")?.multiArrayValue else {
            throw NSError(
                domain: "SpeechSeparator",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Missing expected outputs from DeepFilterNet3"]
            )
        }

        // 3. Per-bin speech ratio r[t, k] in [0, 1]: the band mask above the deep filter's
        //    bins, the 5-tap deep filter's gain within them.
        var ratio = [Float](repeating: 0, count: frames * bins)
        let maskVals = Self.readMultiArrayAsFloats(maskArray)
        let coefsVals = Self.readMultiArrayAsFloats(coefsArray)
        let lsnrVals = Self.readMultiArrayAsFloats(lsnrArray)

        for t in 0 ..< frames {
            let specBase = t * bins
            var bin = 0
            for b in 0 ..< Self.nbERB {
                let m = max(0, min(1, maskVals[t * Self.nbERB + b]))
                for _ in 0 ..< Self.erbWidths[b] {
                    ratio[specBase + bin] = m
                    bin += 1
                }
            }
            // The lowest 96 bins: the 5-tap complex deep filter's gain (frames t-2 … t+2).
            for k in 0 ..< Self.nbDF {
                var dfRe: Float = 0
                var dfIm: Float = 0
                let coefBase = (t * Self.nbDF + k) * (Self.dfOrder * 2)
                for tap in 0 ..< Self.dfOrder {
                    let src = t + tap - 2
                    let xr: Float, xi: Float
                    if src < 0 {
                        xr = pastRe[(src + 2) * bins + k]
                        xi = pastIm[(src + 2) * bins + k]
                    } else {
                        xr = specRe[src * bins + k]
                        xi = specIm[src * bins + k]
                    }
                    let cr = coefsVals[coefBase + tap * 2]
                    let ci = coefsVals[coefBase + tap * 2 + 1]
                    dfRe += cr * xr - ci * xi
                    dfIm += cr * xi + ci * xr
                }
                let origMag = hypot(specRe[specBase + k], specIm[specBase + k])
                let dfMag = hypot(dfRe, dfIm)
                // The deep filter alone: DeepFilterNet3 replaces these bins with its output, and
                // the band mask over them is no estimate (about 0.3 whatever plays: clean speech,
                // noise). Blended half and half with it, as this used to be, no bin under 4.8 kHz
                // could go below ~0.15 or above ~0.65.
                ratio[specBase + k] = min(1, dfMag / max(origMag, 1e-7))
            }
        }
        analysisTap?(maskVals, lsnrVals)
        for i in 0 ..< 2 * bins {
            pastRe[i] = specRe[(frames - 2) * bins + i]
            pastIm[i] = specIm[(frames - 2) * bins + i]
        }

        // 4. The speech stem of each split channel, overlap-added on from the last block.
        let reuseAnalysis = analysisChannels.count == 1
        var speech: [[Float]] = []
        speech.reserveCapacity(splitChannels.count)
        var sRe = [Float](repeating: 0, count: Self.fftSize)
        var sIm = [Float](repeating: 0, count: Self.fftSize)
        for (i, c) in splitChannels.enumerated() {
            var acc = [Float](repeating: 0, count: (frames + 1) * hop)
            for n in 0 ..< hop { acc[n] = speechCarry[i][n] }
            for t in 0 ..< frames {
                let offset = t * hop
                let base = t * bins
                if reuseAnalysis {
                    for k in 0 ..< bins { realOut[k] = specRe[base + k]; imagOut[k] = specIm[base + k] }
                } else {
                    for n in 0 ..< Self.fftSize {
                        realIn[n] = input[c][offset + n] * window[n]
                        imagIn[n] = 0
                    }
                    vDSP_DFT_Execute(dftForward, &realIn, &imagIn, &realOut, &imagOut)
                }
                for k in 0 ..< bins {
                    let r = ratio[base + k]
                    let sr = realOut[k] * r
                    let si = imagOut[k] * r
                    sRe[k] = sr
                    sIm[k] = si
                    if k > 0 && k < Self.fftSize / 2 {
                        sRe[Self.fftSize - k] = sr
                        sIm[Self.fftSize - k] = -si
                    }
                }
                vDSP_DFT_Execute(dftInverse, &sRe, &sIm, &realIn, &imagIn)
                let invN = Self.wnorm
                for n in 0 ..< Self.fftSize {
                    acc[offset + n] += realIn[n] * invN * window[n]
                }
            }
            for n in 0 ..< hop { speechCarry[i][n] = acc[frames * hop + n] }
            speech.append(acc)
        }

        // 5. Re-mix the finished samples: level speech, duck the bed under it, soft-limit.
        // The bed of a split channel is the input less its speech (the overlap-add
        // rebuilds the input exactly), so it needs no transform of its own.
        let from = max(0, totalOut - inputBase)
        let to = min(Self.blockOutput, totalIn - inputBase)
        remix(speech: speech, lsnr: lsnrVals, writeFrom: from, writeTo: to, output: &out)
        if to > from { totalOut = inputBase + to }

        for c in 0 ..< channelCount { input[c].removeFirst(Self.blockOutput) }
        inputBase += Self.blockOutput
    }

    private func remix(speech: [[Float]], lsnr: [Float], writeFrom: Int, writeTo: Int, output: inout [[Float]]) {
        let hop = Self.hopSize
        let hopSeconds = Float(hop) / Float(Self.sampleRate)
        let actAttack = 1 - exp(-hopSeconds / 0.025)
        let actRelease = 1 - exp(-hopSeconds / 0.350)
        let levelRate = 1 - exp(-hopSeconds / 0.450)
        let gainAttack = 1 - exp(-hopSeconds / 0.030)
        let gainRelease = 1 - exp(-hopSeconds / 0.350)
        let splitIndex: [Int?] = (0 ..< channelCount).map { splitChannels.firstIndex(of: $0) }

        for h in 0 ..< Self.framesPerChunk {
            let start = h * hop
            let end = start + hop

            // Speech RMS over the split channels, bed RMS over every channel, this 10 ms hop.
            var speechSq: Float = 0
            var bedSq: Float = 0
            for c in 0 ..< channelCount {
                let x = input[c]
                if let s = splitIndex[c].map({ speech[$0] }) {
                    for i in start ..< end {
                        let v = s[i]
                        let b = x[i] - v
                        speechSq += v * v
                        bedSq += b * b
                    }
                } else {
                    for i in start ..< end { bedSq += x[i] * x[i] }
                }
            }
            let speechDB = 10 * log10(max(speechSq / Float(hop * splitChannels.count), 1e-12))
            let bedDB = 10 * log10(max(bedSq / Float(hop * channelCount), 1e-12))

            // Speech activity from DeepFilterNet3's local SNR + speech energy floor.
            let frameSNRBias = h < lsnr.count ? lsnr[h] : -10
            let snrProb = 1.0 / (1.0 + exp(-(frameSNRBias + 4.0) * 0.45))
            let activeTarget: Float = speechDB > -56 ? snrProb : 0
            speechActivityEnv += (activeTarget - speechActivityEnv) * (activeTarget > speechActivityEnv ? actAttack : actRelease)

            if speechDB > -52 && snrProb > 0.45 {
                speechLevelDB = heardSpeech ? speechLevelDB + (speechDB - speechLevelDB) * levelRate : speechDB
                heardSpeech = true
            }

            // Speech gain: bring dialogue toward -24 dBFS (at most +9 dB, -6 dB), gated below -58 dBFS.
            var wantedSpeechDB: Float = heardSpeech ? max(-6, min(9, -24 - speechLevelDB)) : 0
            if speechDB < -58 && wantedSpeechDB > 0 {
                wantedSpeechDB *= max(0, (speechDB + 68) / 10)
            }
            let targetSpeechGain = pow(10, wantedSpeechDB / 20)

            // Bed gain: duck only when speech is active and bed competes with speech.
            let wantedDuckDB = -min(max(0, bedDuckMaxDB), max(0, bedDB - (speechLevelDB + 3))) * speechActivityEnv
            let targetBedGain = pow(10, wantedDuckDB / 20)

            // Each hop ramps from the envelopes' last value to their next one. (It used to ramp
            // to the raw target while the envelope moved only part of the way, so the next hop
            // started back below where this one ended: a step in gain every 10 ms whenever the
            // level was moving, up to ~1.3x for a quiet talker, heard as crackling under speech.)
            let nextSpeechGain = speechGainEnv
                + (targetSpeechGain - speechGainEnv) * (targetSpeechGain < speechGainEnv ? gainAttack : gainRelease)
            let nextBedGain = bedGainEnv
                + (targetBedGain - bedGainEnv) * (targetBedGain < bedGainEnv ? gainAttack : gainRelease)
            hopGainTap?(speechGainEnv, nextSpeechGain, bedGainEnv, nextBedGain)
            let sgStep = (nextSpeechGain - speechGainEnv) / Float(hop)
            let bgStep = (nextBedGain - bedGainEnv) / Float(hop)
            if end > writeFrom && start < writeTo {
                var sg = speechGainEnv
                var bg = bedGainEnv
                for i in start ..< end {
                    sg += sgStep
                    bg += bgStep
                    guard i >= writeFrom && i < writeTo else { continue }
                    for c in 0 ..< channelCount {
                        let x = input[c][i]
                        let y: Float
                        if let s = splitIndex[c].map({ speech[$0][i] }) {
                            y = s * sg + (x - s) * bg
                        } else {
                            y = x * bg
                        }
                        output[c].append(Self.softLimit(y))
                    }
                }
            }
            speechGainEnv = nextSpeechGain
            bedGainEnv = nextBedGain
        }
    }

    private func extractFeatures(
        frameIndex t: Int,
        specRe: [Float],
        specIm: [Float],
        featERB: MLMultiArray,
        featSpec: MLMultiArray
    ) {
        let erbPtr = featERB.dataPointer.assumingMemoryBound(to: Float.self)
        let specPtr = featSpec.dataPointer.assumingMemoryBound(to: Float.self)
        let w = Self.wnorm
        let w2 = w * w
        let alpha = Self.normAlpha
        let oneMinusAlpha = 1.0 - alpha

        var bin = 0
        let erbRow = t * Self.nbERB
        for b in 0 ..< Self.nbERB {
            let width = Self.erbWidths[b]
            var powerSum: Float = 0
            for _ in 0 ..< width {
                let re = specRe[bin]
                let im = specIm[bin]
                powerSum += (re * re + im * im) * w2
                bin += 1
            }
            let meanPower = powerSum / Float(width)
            let db = 10.0 * log10(max(meanPower, 1e-10))
            let mean = alpha * erbNormState[b] + oneMinusAlpha * db
            erbNormState[b] = mean
            erbPtr[erbRow + b] = (db - mean) / 40.0
        }

        let specPlane0 = t * Self.nbDF
        let specPlane1 = Self.framesPerChunk * Self.nbDF + t * Self.nbDF
        for k in 0 ..< Self.nbDF {
            let re = specRe[k] * w
            let im = specIm[k] * w
            let mag = hypot(re, im)
            let state = alpha * unitNormState[k] + oneMinusAlpha * mag
            unitNormState[k] = state
            let invSqrt = 1.0 / sqrt(max(state, 1e-12))
            specPtr[specPlane0 + k] = re * invSqrt
            specPtr[specPlane1 + k] = im * invSqrt
        }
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

    private func updateStates(from outputs: MLFeatureProvider) {
        if let v = outputs.featureValue(for: "erb_ctx_out")?.multiArrayValue { Self.copyFP16ToFP32(v, into: erbCtx) }
        if let v = outputs.featureValue(for: "spec_ctx_out")?.multiArrayValue { Self.copyFP16ToFP32(v, into: specCtx) }
        if let v = outputs.featureValue(for: "c0_ctx_out")?.multiArrayValue { Self.copyFP16ToFP32(v, into: c0Ctx) }
        if let v = outputs.featureValue(for: "h_enc_out")?.multiArrayValue { Self.copyFP16ToFP32(v, into: hEnc) }
        if let v = outputs.featureValue(for: "h_erb_out")?.multiArrayValue { Self.copyFP16ToFP32(v, into: hErb) }
        if let v = outputs.featureValue(for: "h_df_out")?.multiArrayValue { Self.copyFP16ToFP32(v, into: hDF) }
    }

    /// The model's state outputs, fed back as its next inputs (our own packed Float32 arrays).
    private static func copyFP16ToFP32(_ src: MLMultiArray, into dst: MLMultiArray) {
        let values = readMultiArrayAsFloats(src)
        let count = min(values.count, dst.count)
        let dstPtr = dst.dataPointer.assumingMemoryBound(to: Float.self)
        values.withUnsafeBufferPointer { dstPtr.update(from: $0.baseAddress!, count: count) }
    }

    /// `src`'s elements in row-major order of its shape, following its strides. Core ML pads
    /// an output's rows on the Neural Engine: `coefs` [1,100,96,10] comes with its last
    /// dimension 32 apart and `lsnr` [1,100,1] with each value 32 apart. Read as packed, the
    /// deep filter's coefficients were scrambled (random gains under the voice, heard as
    /// crackle) and every frame's SNR but the first read as 0 dB.
    static func readMultiArrayAsFloats(_ src: MLMultiArray) -> [Float] {
        let shape = src.shape.map(\.intValue)
        let strides = src.strides.map(\.intValue)
        let count = shape.reduce(1, *)
        var out = [Float](repeating: 0, count: count)
        guard count > 0 else { return out }
        let rank = shape.count
        let half = src.dataType == .float16
        let raw = UnsafeRawPointer(src.dataPointer)
        var index = [Int](repeating: 0, count: rank)
        var offset = 0
        for i in 0 ..< count {
            if half {
                #if arch(arm64)
                out[i] = Float(raw.load(fromByteOffset: offset * 2, as: Float16.self))
                #else
                out[i] = float16BitsToFloat(raw.load(fromByteOffset: offset * 2, as: UInt16.self))
                #endif
            } else {
                out[i] = raw.load(fromByteOffset: offset * 4, as: Float.self)
            }
            // Next index, last dimension fastest.
            var d = rank - 1
            while d >= 0 {
                index[d] += 1
                offset += strides[d]
                if index[d] < shape[d] { break }
                offset -= strides[d] * shape[d]
                index[d] = 0
                d -= 1
            }
        }
        return out
    }

    @inline(__always)
    private static func float16BitsToFloat(_ bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exp = Int((bits >> 10) & 0x1F)
        let mant = UInt32(bits & 0x03FF)
        if exp == 0 {
            if mant == 0 { return Float(bitPattern: sign) }
            var m = mant
            var e = -14
            while (m & 0x0400) == 0 { m <<= 1; e -= 1 }
            m &= 0x03FF
            let fExp = UInt32(e + 127) << 23
            return Float(bitPattern: sign | fExp | (m << 13))
        } else if exp == 31 {
            return Float(bitPattern: sign | 0x7F80_0000 | (mant << 13))
        }
        let fExp = UInt32(exp - 15 + 127) << 23
        return Float(bitPattern: sign | fExp | (mant << 13))
    }

    private static func initialERBNormState() -> [Float] {
        (0 ..< nbERB).map { i in -60.0 + (-30.0) * Float(i) / Float(nbERB - 1) }
    }

    private static func initialUnitNormState() -> [Float] {
        (0 ..< nbDF).map { i in 0.001 + (0.0001 - 0.001) * Float(i) / Float(nbDF - 1) }
    }

    private static func zeroArray(_ shape: [Int]) throws -> MLMultiArray {
        let arr = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: .float32)
        zeroFill(arr)
        return arr
    }

    private static func zeroFill(_ arr: MLMultiArray) {
        let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
        ptr.initialize(repeating: 0, count: arr.count)
    }
}

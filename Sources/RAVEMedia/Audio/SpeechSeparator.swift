/*
 RAVEMedia - Core ML + vDSP lookahead speech separator for Stable Audio.

 Replaces wideband dynamics compression when the DeepFilterNet3 Core ML model
 is installed:
 1. Computes 48 kHz STFT (N = 960, hop = 480, Vorbis window) via `vDSP_DFT_zop`.
 2. Runs DeepFilterNet3-Stream-T100 (100-frame / 1.0 s chunks, stateful GRU/conv
    context) on the Apple Neural Engine / GPU to obtain ERB speech masks,
    5-tap complex deep-filter coefficients, and per-frame local SNR (`lsnr`).
 3. Splits every channel losslessly into a speech stem S and a residual bed B
    (S + B == X), then re-mixes with lookahead loudness levelling on S and
    speech-triggered attenuation on B so dialogue stays clear without pumping
    or ducking the whole mix.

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

    private static let erbWidths: [Int] = [
        2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 5, 5, 7,
        7, 8, 10, 12, 13, 15, 18, 20, 24, 28, 31, 37, 42, 50, 56, 67,
    ]
    private static let wnorm: Float = 1.0 / Float(fftSize)
    private static let normAlpha: Float = 0.99

    private static let ceilingLinear: Float = 0.89125 // -1 dBFS
    private static let kneeLinear: Float = 0.70795    // -3 dBFS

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

    // Lookahead gain envelopes (carried across chunks).
    private var speechActivityEnv: Float = 0
    private var speechLevelDB: Float = -27
    private var heardSpeech: Bool = false
    private var speechGainEnv: Float = 1
    private var bedGainEnv: Float = 1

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

        // Vorbis window: sin(pi/2 * sin^2(pi*(n+0.5)/N))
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
    }

    deinit {
        vDSP_DFT_DestroySetup(dftForward)
        vDSP_DFT_DestroySetup(dftInverse)
    }

    /// Resets recurrent and envelope states (call on seek or track switch).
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
    }

    /// Processes planar 48 kHz Float32 audio in place.
    /// `channels` can be mono, stereo, or surround; `lfeChannelIndex` (if any)
    /// is treated as pure bed.
    public func processPlanar(
        _ channels: inout [[Float]],
        lfeChannelIndex: Int? = nil,
        bedDuckMaxDB: Float = 10
    ) throws {
        let chCount = channels.count
        guard chCount > 0, let frameCount = channels.first?.count, frameCount > 0 else { return }

        // Pad to an integer multiple of hopSize (at least 1 chunk = 100 frames)
        // for clean STFT overlap-add, then trim back to frameCount.
        let totalHops = max(Self.framesPerChunk, ((frameCount + Self.hopSize - 1) / Self.hopSize))
        let chunkCount = (totalHops + Self.framesPerChunk - 1) / Self.framesPerChunk
        let paddedHops = chunkCount * Self.framesPerChunk
        let paddedSamples = paddedHops * Self.hopSize + Self.fftSize

        // Build mono analysis signal (average of non-LFE channels).
        var mono = [Float](repeating: 0, count: paddedSamples)
        let activeChannels = (0 ..< chCount).filter { $0 != lfeChannelIndex }
        let invActive = 1.0 / Float(max(1, activeChannels.count))
        for c in activeChannels {
            let count = min(frameCount, channels[c].count)
            for i in 0 ..< count {
                mono[i] += channels[c][i] * invActive
            }
        }

        // Pad per-channel buffers for STFT/iSTFT.
        var padded = channels.map { ch -> [Float] in
            var buf = [Float](repeating: 0, count: paddedSamples)
            let count = min(frameCount, ch.count)
            buf.replaceSubrange(0 ..< count, with: ch[0 ..< count])
            return buf
        }
        var speechOut = Array(repeating: [Float](repeating: 0, count: paddedSamples), count: chCount)
        var bedOut = Array(repeating: [Float](repeating: 0, count: paddedSamples), count: chCount)

        // Scratch buffers for DFT.
        var realIn = [Float](repeating: 0, count: Self.fftSize)
        var imagIn = [Float](repeating: 0, count: Self.fftSize)
        var realOut = [Float](repeating: 0, count: Self.fftSize)
        var imagOut = [Float](repeating: 0, count: Self.fftSize)

        let featERB = try Self.zeroArray([1, 1, Self.framesPerChunk, Self.nbERB])
        let featSpec = try Self.zeroArray([1, 2, Self.framesPerChunk, Self.nbDF])

        var monoSpecRe = [Float](repeating: 0, count: Self.framesPerChunk * Self.numBins)
        var monoSpecIm = [Float](repeating: 0, count: Self.framesPerChunk * Self.numBins)
        var frameLSNR = [Float](repeating: 0, count: paddedHops)

        for chunk in 0 ..< chunkCount {
            let hopStart = chunk * Self.framesPerChunk
            // 1. Forward STFT on mono + extract DeepFilterNet3 features.
            for t in 0 ..< Self.framesPerChunk {
                let sampleOffset = (hopStart + t) * Self.hopSize
                forwardSTFT(
                    samples: mono,
                    offset: sampleOffset,
                    realIn: &realIn,
                    imagIn: &imagIn,
                    realOut: &realOut,
                    imagOut: &imagOut
                )
                let base = t * Self.numBins
                for k in 0 ..< Self.numBins {
                    monoSpecRe[base + k] = realOut[k]
                    monoSpecIm[base + k] = imagOut[k]
                }
                extractFeatures(
                    frameIndex: t,
                    specRe: realOut,
                    specIm: imagOut,
                    featERB: featERB,
                    featSpec: featSpec
                )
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

            // 3. Compute per-bin speech ratio r[t, k] in [0, 1] from mask + 5-tap DF coefs.
            var ratio = [Float](repeating: 0, count: Self.framesPerChunk * Self.numBins)
            let maskVals = Self.readMultiArrayAsFloats(maskArray)
            let coefsVals = Self.readMultiArrayAsFloats(coefsArray)
            let lsnrVals = Self.readMultiArrayAsFloats(lsnrArray)

            for t in 0 ..< Self.framesPerChunk {
                frameLSNR[hopStart + t] = lsnrVals[t]
                let specBase = t * Self.numBins
                var bin = 0
                for b in 0 ..< Self.nbERB {
                    let m = max(0, min(1, maskVals[t * Self.nbERB + b]))
                    let width = Self.erbWidths[b]
                    for _ in 0 ..< width {
                        ratio[specBase + bin] = m
                        bin += 1
                    }
                }
                // Refine lowest 96 bins with 5-tap complex deep filter magnitude.
                for k in 0 ..< Self.nbDF {
                    var dfRe: Float = 0
                    var dfIm: Float = 0
                    let coefBase = (t * Self.nbDF + k) * (Self.dfOrder * 2)
                    for tap in 0 ..< Self.dfOrder {
                        let srcT = min(Self.framesPerChunk - 1, max(0, t + tap - 2))
                        let idx = srcT * Self.numBins + k
                        let xr = monoSpecRe[idx]
                        let xi = monoSpecIm[idx]
                        let cr = coefsVals[coefBase + tap * 2]
                        let ci = coefsVals[coefBase + tap * 2 + 1]
                        dfRe += cr * xr - ci * xi
                        dfIm += cr * xi + ci * xr
                    }
                    let origMag = hypot(monoSpecRe[specBase + k], monoSpecIm[specBase + k])
                    let dfMag = hypot(dfRe, dfIm)
                    let dfRatio = min(1, dfMag / max(origMag, 1e-7))
                    // Blend ERB mask with DF ratio in the voice fundamental band.
                    ratio[specBase + k] = max(0, min(1, 0.5 * ratio[specBase + k] + 0.5 * dfRatio))
                }
            }

            // 4. Split each channel's STFT into speech and bed, then iSTFT overlap-add.
            var chSpecRe = [Float](repeating: 0, count: Self.fftSize)
            var chSpecIm = [Float](repeating: 0, count: Self.fftSize)
            var sRe = [Float](repeating: 0, count: Self.fftSize)
            var sIm = [Float](repeating: 0, count: Self.fftSize)
            var bRe = [Float](repeating: 0, count: Self.fftSize)
            var bIm = [Float](repeating: 0, count: Self.fftSize)

            for c in 0 ..< chCount {
                let isLFE = c == lfeChannelIndex
                for t in 0 ..< Self.framesPerChunk {
                    let sampleOffset = (hopStart + t) * Self.hopSize
                    if isLFE {
                        for i in 0 ..< Self.hopSize {
                            bedOut[c][sampleOffset + i] = padded[c][sampleOffset + i]
                        }
                        continue
                    }
                    forwardSTFT(
                        samples: padded[c],
                        offset: sampleOffset,
                        realIn: &realIn,
                        imagIn: &imagIn,
                        realOut: &chSpecRe,
                        imagOut: &chSpecIm
                    )
                    let rBase = t * Self.numBins
                    for k in 0 ..< Self.numBins {
                        let r = ratio[rBase + k]
                        let xr = chSpecRe[k]
                        let xi = chSpecIm[k]
                        let sr = xr * r
                        let si = xi * r
                        sRe[k] = sr
                        sIm[k] = si
                        bRe[k] = xr - sr
                        bIm[k] = xi - si
                        if k > 0 && k < Self.fftSize / 2 {
                            let mirror = Self.fftSize - k
                            sRe[mirror] = sr
                            sIm[mirror] = -si
                            bRe[mirror] = xr - sr
                            bIm[mirror] = -(xi - si)
                        }
                    }
                    inverseSTFTAdd(
                        realSpec: &sRe,
                        imagSpec: &sIm,
                        realOut: &realOut,
                        imagOut: &imagOut,
                        dest: &speechOut[c],
                        offset: sampleOffset
                    )
                    inverseSTFTAdd(
                        realSpec: &bRe,
                        imagSpec: &bIm,
                        realOut: &realOut,
                        imagOut: &imagOut,
                        dest: &bedOut[c],
                        offset: sampleOffset
                    )
                }
            }
        }

        // 5. Lookahead re-mix: level speech, duck bed under active speech, soft-limit.
        remixWithLookahead(
            speech: speechOut,
            bed: bedOut,
            lsnr: frameLSNR,
            frameCount: frameCount,
            bedDuckMaxDB: bedDuckMaxDB,
            output: &channels
        )
    }

    /// Convenience wrapper for an `AVAudioPCMBuffer` (Float32, non-interleaved or interleaved).
    /// Resamples to/from 48 kHz automatically if the buffer uses another rate (e.g. 44.1 kHz).
    public func processBuffer(_ buffer: AVAudioPCMBuffer, bedDuckMaxDB: Float = 10) throws {
        let frames = Int(buffer.frameLength)
        let chCount = Int(buffer.format.channelCount)
        guard frames > 0, chCount > 0 else { return }

        let inputRate = buffer.format.sampleRate
        if abs(inputRate - Self.sampleRate) < 1.0,
           buffer.format.commonFormat == .pcmFormatFloat32,
           !buffer.format.isInterleaved,
           let ptrs = buffer.floatChannelData {
            var planar = (0 ..< chCount).map { c in
                Array(UnsafeBufferPointer(start: ptrs[c], count: frames))
            }
            try processPlanar(&planar, bedDuckMaxDB: bedDuckMaxDB)
            for c in 0 ..< chCount {
                ptrs[c].update(from: planar[c], count: frames)
            }
            return
        }

        // Convert to 48 kHz Float32 planar for processing, then back.
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: buffer.format.channelCount,
            interleaved: false
        ),
        let to48 = AVAudioConverter(from: buffer.format, to: targetFormat),
        let back = AVAudioConverter(from: targetFormat, to: buffer.format) else { return }

        let capacity48 = AVAudioFrameCount(ceil(Double(frames) * Self.sampleRate / max(8000, inputRate))) + 64
        guard let buf48 = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity48) else { return }
        var fed = false
        var err: NSError?
        to48.convert(to: buf48, error: &err) { _, outStatus in
            if fed {
                outStatus.pointee = .endOfStream
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }
        if let err { throw err }

        let frames48 = Int(buf48.frameLength)
        guard frames48 > 0, let ptrs48 = buf48.floatChannelData else { return }
        var planar = (0 ..< chCount).map { c in
            Array(UnsafeBufferPointer(start: ptrs48[c], count: frames48))
        }
        try processPlanar(&planar, bedDuckMaxDB: bedDuckMaxDB)
        for c in 0 ..< chCount {
            ptrs48[c].update(from: planar[c], count: frames48)
        }

        var fedBack = false
        buffer.frameLength = 0
        back.convert(to: buffer, error: &err) { _, outStatus in
            if fedBack {
                outStatus.pointee = .endOfStream
                return nil
            }
            fedBack = true
            outStatus.pointee = .haveData
            return buf48
        }
        if let err { throw err }
    }

    // MARK: - Private DSP

    private func forwardSTFT(
        samples: [Float],
        offset: Int,
        realIn: inout [Float],
        imagIn: inout [Float],
        realOut: inout [Float],
        imagOut: inout [Float]
    ) {
        for n in 0 ..< Self.fftSize {
            realIn[n] = samples[offset + n] * window[n]
            imagIn[n] = 0
        }
        vDSP_DFT_Execute(dftForward, &realIn, &imagIn, &realOut, &imagOut)
    }

    private func inverseSTFTAdd(
        realSpec: inout [Float],
        imagSpec: inout [Float],
        realOut: inout [Float],
        imagOut: inout [Float],
        dest: inout [Float],
        offset: Int
    ) {
        vDSP_DFT_Execute(dftInverse, &realSpec, &imagSpec, &realOut, &imagOut)
        let invN = Self.wnorm
        for n in 0 ..< Self.fftSize {
            dest[offset + n] += realOut[n] * invN * window[n]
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

    private func remixWithLookahead(
        speech: [[Float]],
        bed: [[Float]],
        lsnr: [Float],
        frameCount: Int,
        bedDuckMaxDB: Float,
        output: inout [[Float]]
    ) {
        let chCount = output.count
        let hop = Self.hopSize
        let totalHops = (frameCount + hop - 1) / hop
        let hopSeconds = Float(hop) / Float(Self.sampleRate)
        let actAttack = 1 - exp(-hopSeconds / 0.025)
        let actRelease = 1 - exp(-hopSeconds / 0.350)
        let levelRate = 1 - exp(-hopSeconds / 0.450)
        let gainAttack = 1 - exp(-hopSeconds / 0.030)
        let gainRelease = 1 - exp(-hopSeconds / 0.350)

        for h in 0 ..< totalHops {
            let start = h * hop
            let end = min(frameCount, start + hop)
            let n = end - start
            guard n > 0 else { continue }

            // Measure speech & bed RMS over this 10 ms hop.
            var speechSq: Float = 0
            var bedSq: Float = 0
            for c in 0 ..< chCount {
                for i in start ..< end {
                    let s = speech[c][i]
                    let b = bed[c][i]
                    speechSq += s * s
                    bedSq += b * b
                }
            }
            let denom = Float(n * chCount)
            let speechDB = 10 * log10(max(speechSq / denom, 1e-12))
            let bedDB = 10 * log10(max(bedSq / denom, 1e-12))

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

            let sgStep = (targetSpeechGain - speechGainEnv) / Float(n)
            let bgStep = (targetBedGain - bedGainEnv) / Float(n)
            var sg = speechGainEnv
            var bg = bedGainEnv
            for i in start ..< end {
                sg += sgStep
                bg += bgStep
                for c in 0 ..< chCount {
                    output[c][i] = Self.softLimit(speech[c][i] * sg + bed[c][i] * bg)
                }
            }
            speechGainEnv += (targetSpeechGain - speechGainEnv) * (targetSpeechGain < speechGainEnv ? gainAttack : gainRelease)
            bedGainEnv += (targetBedGain - bedGainEnv) * (targetBedGain < bedGainEnv ? gainAttack : gainRelease)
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

    private static func copyFP16ToFP32(_ src: MLMultiArray, into dst: MLMultiArray) {
        let count = min(src.count, dst.count)
        let dstPtr = dst.dataPointer.assumingMemoryBound(to: Float.self)
        if src.dataType == .float16 {
            #if arch(arm64)
            let srcPtr = src.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0 ..< count { dstPtr[i] = Float(srcPtr[i]) }
            #else
            let srcPtr = src.dataPointer.assumingMemoryBound(to: UInt16.self)
            for i in 0 ..< count { dstPtr[i] = float16BitsToFloat(srcPtr[i]) }
            #endif
        } else {
            let srcPtr = src.dataPointer.assumingMemoryBound(to: Float.self)
            dstPtr.update(from: srcPtr, count: count)
        }
    }

    private static func readMultiArrayAsFloats(_ src: MLMultiArray) -> [Float] {
        let count = src.count
        var out = [Float](repeating: 0, count: count)
        if src.dataType == .float16 {
            #if arch(arm64)
            let ptr = src.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0 ..< count { out[i] = Float(ptr[i]) }
            #else
            let ptr = src.dataPointer.assumingMemoryBound(to: UInt16.self)
            for i in 0 ..< count { out[i] = float16BitsToFloat(ptr[i]) }
            #endif
        } else {
            let ptr = src.dataPointer.assumingMemoryBound(to: Float.self)
            out.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress?.update(from: ptr, count: count)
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

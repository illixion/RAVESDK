import Accelerate
import AVFoundation
import CoreML
import Foundation
import Testing
@testable import RAVEMedia

/// The separator as a stream: pieces of any size give the same audio as the whole, and in
/// 5.1 the ambience in the other channels is left alone. Needs the model; skipped without it
/// (`build/tmp-dfn3/compiled/…`, or the installed one).
@Suite("SpeechSeparator stream")
struct SpeechSeparatorStreamTests {
    static var modelURL: URL? {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "build/tmp-dfn3/compiled/DeepFilterNet3-Stream-T100-fp16.mlmodelc")
        return FileManager.default.fileExists(atPath: fixture.path) ? fixture : SpeechEnhancementModelManager.compiledModelURL()
    }

    static let layout51 = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A)! // L R C LFE Ls Rs

    /// 5.1: a voiced talker with pauses in C, office-like noise in every channel.
    static func scene(seconds: Double) -> [[Float]] {
        let n = Int(seconds * 48_000)
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func noise() -> Float {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Int64(bitPattern: seed) >> 11) / Float(1 << 52)
        }
        var out = Array(repeating: [Float](repeating: 0, count: n), count: 6)
        var lowpass = [Float](repeating: 0, count: 6)
        var phase = 0.0
        for i in 0 ..< n {
            let t = Double(i) / 48_000
            let syllables = max(0, sin(2 * .pi * 3.0 * t))
            let talking = Int(t / 2.0) % 3 != 2 ? 1.0 : 0.0
            phase += 2 * .pi * (140 + 25 * sin(2 * .pi * 0.7 * t)) / 48_000
            var voiced = 0.0
            for h in 1 ... 20 { voiced += sin(Double(h) * phase) / Double(h) }
            let voice = Float(0.06 * voiced * syllables * talking)
            for c in 0 ..< 6 {
                lowpass[c] += (noise() - lowpass[c]) * 0.15
                out[c][i] = lowpass[c] * 0.02 + (c == 2 ? voice : 0)
            }
        }
        return out
    }

    /// The smallest output/input RMS ratio over 2.5 ms windows of channel `c`.
    static func worstDip(_ x: [[Float]], _ y: [[Float]], channel c: Int, from: Int) -> Double {
        let w = 120
        var worst = Double.infinity
        var i = from
        while i + w <= min(x[c].count, y[c].count) {
            var sx = 0.0, sy = 0.0
            for k in i ..< i + w { sx += Double(x[c][k] * x[c][k]); sy += Double(y[c][k] * y[c][k]) }
            worst = min(worst, (sy / max(sx, 1e-20)).squareRoot())
            i += w
        }
        return worst
    }

    @Test func rolesComeFromTheLayout() {
        let roles = SpeechSeparator.ChannelRoles(layout: Self.layout51, channelCount: 6)
        #expect(roles == SpeechSeparator.ChannelRoles(center: 2, lfe: 3))
        let stereo = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Stereo)!
        #expect(SpeechSeparator.ChannelRoles(layout: stereo, channelCount: 2) == SpeechSeparator.ChannelRoles())
        #expect(SpeechSeparator.ChannelRoles.alac(channelCount: 6) == SpeechSeparator.ChannelRoles(center: 0, lfe: 5))
        #expect(SpeechSeparator.ChannelRoles.alac(channelCount: 8) == SpeechSeparator.ChannelRoles(center: 0, lfe: 7))
    }

    /// AC-3 5.1 arrives as one 1536-frame buffer per packet. Pushed through the stream piece
    /// by piece, the output matches processing the whole, with no gap where pieces meet
    /// (each piece used to fade in from silence: -42 dB dips 31 times a second).
    @Test func packetSizedPiecesMatchTheWhole() throws {
        guard let url = Self.modelURL else { return }
        let input = Self.scene(seconds: 5)
        let roles = SpeechSeparator.ChannelRoles(layout: Self.layout51, channelCount: 6)

        var whole = input
        try SpeechSeparator(compiledModelURL: url).processPlanar(&whole, roles: roles)

        let separator = try SpeechSeparator(compiledModelURL: url)
        separator.begin(channelCount: 6, roles: roles)
        var streamed = Array(repeating: [Float](), count: 6)
        var start = 0
        while start < input[0].count {
            let end = min(start + 1536, input[0].count)
            let out = try separator.push(input.map { Array($0[start ..< end]) })
            for c in 0 ..< 6 { streamed[c] += out[c] }
            start = end
        }
        let tail = try separator.finish()
        for c in 0 ..< 6 { streamed[c] += tail[c] }

        #expect(streamed[0].count == input[0].count)
        var maxDiff: Float = 0
        for c in 0 ..< 6 {
            for i in 0 ..< input[c].count { maxDiff = max(maxDiff, abs(streamed[c][i] - whole[c][i])) }
        }
        #expect(maxDiff < 1e-4)
        let dip = Self.worstDip(input, streamed, channel: 0, from: 48_000)
        #expect(dip > 0.3, "left channel dips to \(dip) of its level")
    }

    /// In 5.1 only the centre is split: the ambience in L, R and the surrounds gets the bed's
    /// smooth gain, never the voice's spectral mask.
    @Test func surroundAmbienceIsNotMasked() throws {
        guard let url = Self.modelURL else { return }
        let input = Self.scene(seconds: 4)
        var output = input
        try SpeechSeparator(compiledModelURL: url)
            .processPlanar(&output, roles: SpeechSeparator.ChannelRoles(layout: Self.layout51, channelCount: 6))
        for c in [0, 1, 4, 5] {
            // One gain for every channel but the centre, sample by sample.
            for i in stride(from: 48_000, to: input[c].count, by: 997) where abs(input[c][i]) > 1e-3 {
                let gain = output[c][i] / input[c][i]
                let reference = output[0][i] / input[0][i]
                if abs(input[0][i]) > 1e-3 { #expect(abs(gain - reference) < 1e-3) }
            }
        }
        let dip = Self.worstDip(input, output, channel: 0, from: 48_000)
        #expect(dip > 0.3, "left channel dips to \(dip) of its level")
    }
    /// Core ML pads an output's rows on the Neural Engine (`coefs` [1,100,96,10] came with its
    /// last dimension 32 apart, `lsnr` [1,100,1] each value 32 apart). Reading them as packed
    /// scrambled the deep filter and zeroed the SNR.
    @Test func paddedOutputsAreReadInOrder() throws {
        let shape = [2, 3, 2], strides = [96, 32, 1]
        let storage = UnsafeMutablePointer<Float16>.allocate(capacity: 192)
        storage.initialize(repeating: -1, count: 192)
        for a in 0 ..< 2 { for b in 0 ..< 3 { for c in 0 ..< 2 {
            storage[a * 96 + b * 32 + c] = Float16(a * 100 + b * 10 + c)
        } } }
        let array = try MLMultiArray(dataPointer: storage, shape: shape.map { NSNumber(value: $0) }, dataType: .float16,
                                     strides: strides.map { NSNumber(value: $0) }) { $0.deallocate() }
        #expect(SpeechSeparator.readMultiArrayAsFloats(array) == [0, 1, 10, 11, 20, 21, 100, 101, 110, 111, 120, 121])
    }

    /// Each hop's gains start where the last hop's ended. They used to ramp to the raw target
    /// while the envelope moved part of the way, so every hop began with a step back: a click
    /// every 10 ms while the level moved, heard as crackling under a talker.
    @Test func gainsRampWithoutSteps() throws {
        guard let url = Self.modelURL else { return }
        let separator = try SpeechSeparator(compiledModelURL: url)
        var hops: [(Float, Float, Float, Float)] = []
        separator.hopGainTap = { hops.append(($0, $1, $2, $3)) }
        var audio = Self.scene(seconds: 4)
        try separator.processPlanar(&audio, roles: SpeechSeparator.ChannelRoles(layout: Self.layout51, channelCount: 6))
        #expect(hops.count > 300)
        var moved: Float = 0, worstStep: Float = 0
        for (previous, hop) in zip(hops, hops.dropFirst()) {
            worstStep = max(worstStep, abs(hop.0 - previous.1), abs(hop.2 - previous.3))
            moved = max(moved, abs(hop.1 - hop.0))
        }
        #expect(moved > 0.001, "the speech gain never moved, so this checked nothing")
        #expect(worstStep < 1e-6)
    }

    /// The model's SNR is read for every frame (padded rows read as packed gave frame 0's
    /// value and zeros), and its band mask lines up with the frame it was fed: talking frames
    /// get a higher mask in the bands above the deep filter than silent ones, best at no shift
    /// (its convolutions look two frames ahead, which the stateful export doesn't feed itself).
    @Test func snrAndMaskFollowTheVoice() throws {
        guard let url = Self.modelURL else { return }
        let separator = try SpeechSeparator(compiledModelURL: url)
        var masks: [Float] = [], snrs: [Float] = []
        separator.analysisTap = { masks += $0; snrs += $1 }
        let seconds = 6.0
        var audio = Self.scene(seconds: seconds)
        try separator.processPlanar(&audio, roles: SpeechSeparator.ChannelRoles(layout: Self.layout51, channelCount: 6))
        let frames = min(snrs.count, Int(seconds * 100))
        // The scene talks in 4 of every 6 seconds, in syllables 6 a second.
        func talking(_ t: Int) -> Double {
            let time = Double(t) * 0.01
            return Int(time / 2.0) % 3 != 2 ? max(0, sin(2 * .pi * 3.0 * time)) : 0
        }
        var talkingSNR: [Float] = [], silentSNR: [Float] = []
        for t in 100 ..< frames {
            if talking(t) > 0.5 { talkingSNR.append(snrs[t]) } else if Int(Double(t) * 0.01 / 2.0) % 3 == 2 { silentSNR.append(snrs[t]) }
        }
        let meanTalking = talkingSNR.reduce(0, +) / Float(max(1, talkingSNR.count))
        let meanSilent = silentSNR.reduce(0, +) / Float(max(1, silentSNR.count))
        #expect(meanTalking > meanSilent + 6, "SNR \(meanTalking) dB talking, \(meanSilent) dB not")
        #expect(talkingSNR.filter { $0 == 0 }.count < talkingSNR.count / 10)

        func correlation(shift: Int) -> Double {
            var xs: [Double] = [], ys: [Double] = []
            for t in 100 ..< frames - 4 {
                var m = 0.0
                for b in 21 ..< 32 { m += Double(masks[t * 32 + b]) }
                xs.append(m); ys.append(talking(t + shift))
            }
            let n = Double(xs.count), mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
            var sxy = 0.0, sxx = 0.0, syy = 0.0
            for (x, y) in zip(xs, ys) { sxy += (x - mx) * (y - my); sxx += (x - mx) * (x - mx); syy += (y - my) * (y - my) }
            return sxy / max(1e-12, (sxx * syy).squareRoot())
        }
        let byShift = (-3 ... 3).map { ($0, correlation(shift: $0)) }
        let best = byShift.max { $0.1 < $1.1 }!
        #expect(best.1 > 0.3, "mask doesn't follow the voice: \(byShift)")
        #expect(abs(best.0) <= 1, "mask is \(best.0) frames off: \(byShift)")
    }
    /// A separator given back is handed out again warm, not loaded anew (the first load on a
    /// Vision Pro took 28.6 s).
    @Test func thePoolHandsOutWarmSeparators() throws {
        guard let url = Self.modelURL else { return }
        let pool = SpeechSeparatorPool()
        let first = try pool.checkOut(url)
        pool.checkIn(first, modelURL: url)
        let again = try pool.checkOut(url)
        #expect(again === first)
        #expect(!pool.isLoading)
        pool.checkIn(again, modelURL: url)
    }
}



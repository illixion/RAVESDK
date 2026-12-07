import AVFoundation
import Foundation
import Testing
@testable import RAVEMedia

@Suite("StableAudioCompressor")
struct StableAudioCompressorTests {
    private static func makeSine(dbFS: Float, frames: Int, rate: Double = 48_000, hz: Double = 440) -> [Float] {
        let rmsTarget = powf(10, dbFS / 20)
        let peak = rmsTarget * sqrt(2)
        return (0 ..< frames).map { i in
            peak * sinf(Float(2 * Double.pi * hz * Double(i) / rate))
        }
    }

    private static func rmsDB(_ samples: ArraySlice<Float>) -> Float {
        let sumSq = samples.reduce(Float(0)) { $0 + $1 * $1 }
        return 10 * log10f(max(sumSq / Float(samples.count), 1e-12))
    }

    @Test func quietSignalIsLiftedTowardTarget() {
        let rate = 48_000.0
        let frames = Int(rate * 1.5)
        var samples = Self.makeSine(dbFS: -38, frames: frames, rate: rate)
        let beforeDB = Self.rmsDB(samples[(frames / 2)...])

        let compressor = StableAudioCompressor(sampleRate: rate, channelCount: 1)
        compressor.setEnabled(true)
        compressor.configure(sampleRate: rate, channelCount: 1)
        samples.withUnsafeMutableBufferPointer { buf in
            compressor.processInterleaved(buf.baseAddress!, channels: 1, frames: frames)
        }
        let afterDB = Self.rmsDB(samples[(frames / 2)...])
        #expect(afterDB - beforeDB > 3.0)
    }

    @Test func loudSignalIsCompressedAndLimitedBelowCeiling() {
        let rate = 48_000.0
        let frames = Int(rate * 1.0)
        var samples = Self.makeSine(dbFS: -6, frames: frames, rate: rate)
        let beforeDB = Self.rmsDB(samples[(frames / 2)...])

        let compressor = StableAudioCompressor(sampleRate: rate, channelCount: 1)
        compressor.setEnabled(true)
        compressor.configure(sampleRate: rate, channelCount: 1)
        samples.withUnsafeMutableBufferPointer { buf in
            compressor.processInterleaved(buf.baseAddress!, channels: 1, frames: frames)
        }
        let afterDB = Self.rmsDB(samples[(frames / 2)...])
        let maxPeak = samples.map(abs).max() ?? 0
        #expect(afterDB < beforeDB - 3.0)
        #expect(maxPeak <= 0.90)
    }

    @Test func roomToneBelowNoiseFloorIsNotLifted() {
        let rate = 48_000.0
        let frames = Int(rate * 1.0)
        var samples = Self.makeSine(dbFS: -70, frames: frames, rate: rate)
        let beforeDB = Self.rmsDB(samples[(frames / 2)...])

        let compressor = StableAudioCompressor(sampleRate: rate, channelCount: 1)
        compressor.setEnabled(true)
        compressor.configure(sampleRate: rate, channelCount: 1)
        samples.withUnsafeMutableBufferPointer { buf in
            compressor.processInterleaved(buf.baseAddress!, channels: 1, frames: frames)
        }
        let afterDB = Self.rmsDB(samples[(frames / 2)...])
        #expect(abs(afterDB - beforeDB) < 0.2)
    }

    @Test func stereoChannelLinkingPreservesBalance() {
        let rate = 48_000.0
        let frames = Int(rate * 1.0)
        var left = Self.makeSine(dbFS: -32, frames: frames, rate: rate, hz: 440)
        var right = Self.makeSine(dbFS: -38, frames: frames, rate: rate, hz: 660)
        var interleaved = [Float](repeating: 0, count: frames * 2)
        for i in 0 ..< frames {
            interleaved[i * 2] = left[i]
            interleaved[i * 2 + 1] = right[i]
        }

        let compressor = StableAudioCompressor(sampleRate: rate, channelCount: 2)
        compressor.setEnabled(true)
        compressor.configure(sampleRate: rate, channelCount: 2)
        interleaved.withUnsafeMutableBufferPointer { buf in
            compressor.processInterleaved(buf.baseAddress!, channels: 2, frames: frames)
        }
        for i in 0 ..< frames {
            left[i] = interleaved[i * 2]
            right[i] = interleaved[i * 2 + 1]
        }
        let diff = Self.rmsDB(left[(frames / 2)...]) - Self.rmsDB(right[(frames / 2)...])
        #expect(abs(diff - 6.0) < 0.2)
    }

    @Test func disabledCompressorPassesThroughBitIdentically() {
        let frames = 2048
        let original = Self.makeSine(dbFS: -35, frames: frames)
        var samples = original
        let compressor = StableAudioCompressor(sampleRate: 48_000, channelCount: 1)
        compressor.setEnabled(false)
        samples.withUnsafeMutableBufferPointer { buf in
            compressor.processInterleaved(buf.baseAddress!, channels: 1, frames: frames)
        }
        #expect(samples == original)
    }

    @MainActor
    @Test func bypassSuppressesRealTimeCompressionPerItem() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stable-bypass-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let rate = 48_000.0
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true)!
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
            let frames = AVAudioFrameCount(rate * 1.0)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames
            let data = buffer.int16ChannelData![0]
            // Quiet -38 dBFS tone
            let peak = pow(10.0, -38.0 / 20.0) * sqrt(2.0) * 32767.0
            for i in 0 ..< Int(frames) { data[i] = Int16(peak * sin(2 * Double.pi * 440 * Double(i) / rate)) }
            try file.write(from: buffer)
        }

        let suiteName = "StableBypassTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let eq = RAVEAudioEQ(defaults: defaults, saveDelay: .zero)
        eq.stableAudioEnabled = true

        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        _ = await eq.attach(to: item)
        eq.setStableAudioBypass(true, for: item)
        let mix = item.audioMix
        item.audioMix = nil

        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: 1,
        ])
        output.audioMix = mix
        reader.add(output)
        #expect(reader.startReading())
        var readSamples: [Float] = []
        while let sampleBuffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(sampleBuffer) {
            let len = CMBlockBufferGetDataLength(block)
            var chunk = [Float](repeating: 0, count: len / 4)
            chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len, destination: $0.baseAddress!) }
            readSamples += chunk
        }
        let rms = Self.rmsDB(readSamples[(readSamples.count / 2)...])
        // Bypassed: should stay near -38 dBFS, not boosted toward -24 dBFS.
        #expect(abs(rms - (-38.0)) < 1.0)
    }
}

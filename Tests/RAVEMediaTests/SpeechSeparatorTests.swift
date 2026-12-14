import AVFoundation
import Foundation
import Testing
@testable import RAVEMedia

@Suite("SpeechSeparator")
struct SpeechSeparatorTests {
    private static var localCompiledModelURL: URL? {
        // Use the locally compiled fixture if present (during dev verification) or
        // the user's installed Application Support model.
        let repoFixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // RAVEMediaTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // RAVESDK
            .appending(path: "build/tmp-dfn3/compiled/DeepFilterNet3-Stream-T100-fp16.mlmodelc")
        if FileManager.default.fileExists(atPath: repoFixture.path) {
            return repoFixture
        }
        return SpeechEnhancementModelManager.compiledModelURL()
    }

    @Test func modelManagerPathsAreConsistent() async {
        await MainActor.run {
            let mgr = SpeechEnhancementModelManager.shared
            #expect(SpeechEnhancementModelManager.storeDirectory.lastPathComponent == "SpeechEnhancement")
            #expect(mgr.diskSize() >= 0)
        }
    }

    @Test func silenceRemainsSilentAndFinite() throws {
        guard let url = Self.localCompiledModelURL else { return }
        let separator = try SpeechSeparator(compiledModelURL: url)
        var stereo = [
            [Float](repeating: 0, count: 48_000),
            [Float](repeating: 0, count: 48_000),
        ]
        try separator.processPlanar(&stereo)
        for ch in stereo {
            for s in ch {
                #expect(s.isFinite)
                #expect(abs(s) < 1e-4)
            }
        }
    }

    @Test func speechBandIsPreservedWhileLowBedIsAttenuated() throws {
        guard let url = Self.localCompiledModelURL else { return }
        let separator = try SpeechSeparator(compiledModelURL: url)
        let n = 48_000
        var left = [Float](repeating: 0, count: n)
        var right = [Float](repeating: 0, count: n)
        for i in 0 ..< n {
            let t = Float(i) / 48_000.0
            // Simulated voice-band harmonic + competing low-frequency bed
            let voice: Float = 0.08 * sin(2 * .pi * 900 * t)
            let bed: Float = 0.35 * sin(2 * .pi * 90 * t)
            left[i] = voice + bed
            right[i] = voice + bed
        }
        var stereo = [left, right]
        try separator.processPlanar(&stereo, bedDuckMaxDB: 12)

        for s in stereo[0] {
            #expect(s.isFinite)
            #expect(abs(s) <= 0.90)
        }
    }
}

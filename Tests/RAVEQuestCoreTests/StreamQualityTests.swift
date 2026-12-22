import Foundation
import Testing
@testable import RAVEMediaCore

/// The quality ladder shared by the Apple players and the Quest app.
@Suite struct StreamQualityTests {
    @Test func stepsDownThroughFourteenFortyP() {
        #expect(LibraryStreamQuality.capped == [.mbps40, .mbps30, .mbps20, .mbps10, .mbps4, .mbps1_5])
        // An 86 Mbps original steps to 4K first, a 35 Mbps one to 1440p.
        #expect(LibraryStreamQuality.stepDown(from: nil, sourceBitrate: 86_000_000) == .mbps40)
        #expect(LibraryStreamQuality.stepDown(from: nil, sourceBitrate: 35_000_000) == .mbps30)
        #expect(LibraryStreamQuality.stepDown(from: .mbps40, sourceBitrate: nil) == .mbps30)
        #expect(LibraryStreamQuality.stepDown(from: .mbps30, sourceBitrate: nil) == .mbps20)
    }

    @Test func readsTheLevelBackOffTheURL() throws {
        let url = try #require(URL(string: "http://h/Videos/1/master.m3u8?VideoBitrate=30000000&AudioBitrate=640000"))
        #expect(LibraryStreamQuality.level(ofStream: url) == .mbps30)
        // A URL saved when the number was the stream's total still reads back.
        let old = try #require(URL(string: "http://h/Videos/1/master.m3u8?MaxStreamingBitrate=30000000&VideoBitrate=29360000"))
        #expect(LibraryStreamQuality.level(ofStream: old) == .mbps30)
        let original = try #require(URL(string: "http://h/Videos/1/master.m3u8?VideoBitrate=200000000"))
        #expect(LibraryStreamQuality.level(ofStream: original) == nil)
    }

    @Test func aLevelIsAVideoBitrateAndNothingElse() {
        #expect(LibraryStreamQuality.mbps30.videoBitrate == 30_000_000 && LibraryStreamQuality.mbps30.title == "30 Mbps")
        #expect(LibraryStreamQuality.mbps1_5.shortTitle == "1.5 Mbps")
        #expect(LibraryStreamQuality.mbps10.caps(sourceBitrate: 12_000_000))
        #expect(!LibraryStreamQuality.mbps10.caps(sourceBitrate: 8_000_000))
    }

    @Test func aMeasuredLinkPassesOverLevelsItCannotCarry() {
        // 4K original, 8 Mbps measured, 5.1 AAC beside it: straight to 4.
        #expect(LibraryStreamQuality.stepDown(from: nil, sourceBitrate: 40_000_000, linkBitrate: 8_000_000,
                                              soundBitrate: 384_000) == .mbps4)
        #expect(LibraryStreamQuality.stepDown(from: .mbps10, sourceBitrate: nil, linkBitrate: nil,
                                              soundBitrate: nil) == .mbps4)
        // At the bottom, the same level again only while the sound has something left to give.
        #expect(LibraryStreamQuality.stepDown(from: .mbps1_5, sourceBitrate: nil, linkBitrate: 1_000_000,
                                              soundBitrate: 768_000) == .mbps1_5)
        #expect(LibraryStreamQuality.stepDown(from: .mbps1_5, sourceBitrate: nil, linkBitrate: 1_000_000,
                                              soundBitrate: 192_000) == nil)
    }

    @Test func theServerShrinksAPictureByItsOwnTable() {
        #expect(LibraryServerPicture.size(width: 3840, height: 2160, videoBitrate: 40_000_000, codec: "h264",
                                          frameRate: 24) == (3840, 2160))
        #expect(LibraryServerPicture.size(width: 3840, height: 2160, videoBitrate: 10_000_000, codec: "h264",
                                          frameRate: 24) == (1920, 1080))
        #expect(LibraryServerPicture.size(width: 1920, height: 800, videoBitrate: 1_500_000, codec: "h264",
                                          frameRate: 24) == (1280, 532))
    }
}

/// The sound rules the Apple players and the Quest app share.
@Suite struct LibraryAudioPlannerTests {
    static let apple = [LibraryAudioDecoder(codec: "aac", maxChannels: 8), LibraryAudioDecoder(codec: "eac3", maxChannels: 8),
                        LibraryAudioDecoder(codec: "flac", maxChannels: 8)]
    static let tracks = [
        LibraryAudioStream(index: 1, codec: "truehd", channels: 8, language: "eng", isDefault: true,
                           spatialFormat: "DolbyAtmos", bitrate: 4_500_000),
        LibraryAudioStream(index: 2, codec: "eac3", channels: 6, language: "eng", spatialFormat: "DolbyAtmos",
                           bitrate: 768_000),
    ]

    static func plan(_ preference: LibraryAudioPreference, quality: LibraryStreamQuality = .auto, link: Int? = nil,
                     objects: LibraryObjectSupport = .unrendered) -> LibraryAudioPlan? {
        LibraryAudioPlanner.plan(tracks, preference: preference, index: nil, quality: quality, linkBitrate: link,
                                 decoders: apple, objects: objects) { track, form, _ in
            (LibraryAudioPlanner.serverTarget(track, form: form, decoders: apple), 10_000_000)
        }
    }

    @Test func byDefaultNothingIsLost() {
        let plan = Self.plan(.automatic)
        #expect(plan?.stream.index == 1 && plan?.target == LibraryAudioTarget(codec: "flac", channels: 8, bitrate: nil))
        #expect(plan?.reason == nil && plan?.isReducedForNetwork == false)
    }

    @Test func eachFormatIsWhatItSays() {
        #expect(Self.plan(.compressed)?.stream.index == 2 && Self.plan(.compressed)?.target == nil)
        #expect(Self.plan(.lossless)?.target?.codec == "flac")
        // Both tracks carry objects, so 5.1 is a mix made from the default.
        #expect(Self.plan(.surround)?.target == LibraryAudioTarget(codec: "flac", channels: 6, bitrate: nil))
        #expect(Self.plan(.objectAudio)?.reason == .noObjectRenderer)
        #expect(Self.plan(.objectAudio, objects: .server(hasObjects: false))?.reason == .noObjectServer)
        #expect(Self.plan(.objectAudio, objects: .server(hasObjects: true))?.reason == nil)
    }

    @Test func aPoorLinkTakesFiveOneThenStereo() {
        let surround = Self.plan(.automatic, quality: .mbps4)
        #expect(surround?.isReducedForNetwork == true && surround?.stream.index == 2 && surround?.needsServer == true)
        let stereo = Self.plan(.automatic, quality: .mbps1_5)
        #expect(stereo?.target == LibraryAudioTarget(codec: "aac", channels: 2, bitrate: 192_000))
        // A fast link keeps everything whatever the level.
        #expect(Self.plan(.automatic, quality: .mbps1_5, link: 100_000_000)?.isReducedForNetwork == false)
    }
}

/// What a player's Quality menu lists for a source.
@Suite struct OfferedStreamQualityTests {
    @Test func onlyLevelsBelowTheSourceAreOffered() {
        // A 30 Mbps film: a cap at or above its own bitrate would only cost an encode.
        let offered = LibraryStreamQuality.offered(sourceBitrate: 30_000_000)
        #expect(offered == [.auto, .original, .mbps20, .mbps10, .mbps4, .mbps1_5])
    }

    @Test func aScopeFilmCountsByItsWidth() {
        // 1920×800 is a 1080p film, not a 720p one.
        #expect(LibraryStreamQuality.pictureClass(width: 1920, height: 800) == 1080)
        #expect(LibraryStreamQuality.pictureClass(width: 3840, height: 1600) == 2160)
        #expect(LibraryStreamQuality.pictureClass(width: 1080, height: 1920) == 1080)
        #expect(LibraryStreamQuality.pictureClass(width: 1280, height: 720) == 720)
        #expect(LibraryStreamQuality.pictureClass(width: 640, height: 360) == 360)
    }

    @Test func aLowBitrateSourceOffersOnlyWhatCapsIt() {
        let offered = LibraryStreamQuality.offered(sourceBitrate: 8_000_000)
        #expect(offered == [.auto, .original, .mbps4, .mbps1_5])
    }

    @Test func aFourKRemuxOffersEveryLevel() {
        let offered = LibraryStreamQuality.offered(sourceBitrate: 60_000_000)
        #expect(offered == [.auto, .original] + LibraryStreamQuality.capped)
    }

    @Test func anUnknownSourceOffersEveryLevel() {
        #expect(LibraryStreamQuality.offered(sourceBitrate: nil)
            == [.auto, .original] + LibraryStreamQuality.capped)
    }
}

/// The picture readout's frame rates.
@Suite struct VideoPictureFormatTests {
    @Test func measuredRatesReadAsTheStandardOnes() {
        #expect(VideoPictureFormat.rateLabel(23.9759) == "23.976")
        #expect(VideoPictureFormat.rateLabel(24.0004) == "24")
        #expect(VideoPictureFormat.rateLabel(29.97) == "29.97")
        #expect(VideoPictureFormat.rateLabel(59.95) == "59.94")
        #expect(VideoPictureFormat.rateLabel(60) == "60")
        #expect(VideoPictureFormat.rateLabel(15.5) == "15.5")
        #expect(VideoPictureFormat.rateLabel(0) == nil)
    }

    @Test func summaryNamesSizeAndRate() {
        #expect(VideoPictureFormat(width: 1920, height: 1080, framesPerSecond: 24000.0 / 1001).summary
            == "1920×1080 · 23.976 fps")
        #expect(VideoPictureFormat(width: 3840, height: 2160).summary == "3840×2160")
    }
}

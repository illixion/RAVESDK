import Foundation
import Testing
import RAVEMediaCore
@testable import RAVEQuestCore

@Suite("Capability-based playback planning")
struct PlaybackPlannerTests {
    /// A headset with no Dolby or DTS decoders and an SDR panel.
    static let headset = DeviceCapabilities(
        containers: ["mp4", "mkv", "webm", "ts", "avi"],
        video: [.init(codec: "h264", maxBitDepth: 8, maxWidth: 4096, maxHeight: 4096),
                .init(codec: "hevc", maxBitDepth: 10, maxWidth: 8192, maxHeight: 4352),
                .init(codec: "vp9", maxBitDepth: 10, maxWidth: 4096, maxHeight: 4096),
                .init(codec: "mpeg4", maxBitDepth: 8, maxWidth: 1920, maxHeight: 1088)],
        audio: [.init(codec: "aac", maxChannels: 8), .init(codec: "flac", maxChannels: 8),
                .init(codec: "opus", maxChannels: 8), .init(codec: "pcm", maxChannels: 8),
                .init(codec: "vorbis", maxChannels: 8)],
        dolbyVision: [], hdrDisplay: false)

    static func video(_ codec: String = "hevc", width: Int = 1920, height: Int = 1080, depth: Int = 8,
                      range: String = "SDR", pixel: String? = nil) -> MediaDescription.Video {
        .init(codec: codec, width: width, height: height, bitDepth: depth, pixelFormat: pixel, rangeType: range,
              bitrate: 20_000_000)
    }

    static func audio(_ index: Int, _ codec: String, profile: String? = nil, channels: Int = 2, language: String = "eng",
                      isDefault: Bool = false, spatial: String? = nil) -> MediaDescription.Audio {
        .init(index: index, codec: codec, profile: profile, channels: channels, language: language,
              name: codec, isDefault: isDefault, spatialFormat: spatial)
    }

    static func media(_ container: String = "mkv", video: MediaDescription.Video? = video(),
                      audio: [MediaDescription.Audio] = [audio(1, "aac", isDefault: true)],
                      subtitles: [MediaDescription.Subtitle] = [], bitrate: Int = 25_000_000) -> MediaDescription {
        MediaDescription(container: container, bitrate: bitrate, video: video, audio: audio, subtitles: subtitles)
    }

    static func decide(_ media: MediaDescription, _ choice: PlaybackChoice = PlaybackChoice(),
                       _ capabilities: DeviceCapabilities? = headset) -> PlaybackDecision {
        PlaybackPlanner.decide(media, capabilities: capabilities, choice: choice)
    }

    static func query(_ decision: PlaybackDecision, _ media: MediaDescription) -> [String: String] {
        Dictionary(uniqueKeysWithValues: PlaybackPlanner.query(decision, media: media).map { ($0.name, $0.value ?? "") })
    }

    @Test func aFileTheDeviceDecodesPlaysAsItIs() {
        for container in ["mkv", "mov,mp4,m4a,3gp,3g2,mj2", "webm"] {
            let decision = Self.decide(Self.media(container))
            #expect(decision.method == .directPlay)
            #expect(decision.reasons.isEmpty)
            #expect(decision.audioOrdinal == 0)
        }
    }

    @Test func anUnreadableContainerIsRemuxedLosslessly() {
        let media = Self.media("m2ts", audio: [Self.audio(1, "aac", channels: 6)])
        let decision = Self.decide(media)
        #expect(decision.method == .remux)
        #expect(decision.reasons == [.container])
        #expect(decision.videoTarget == nil && decision.audioTarget == nil)
        let query = Self.query(decision, media)
        #expect(query["VideoCodec"] == "hevc")
        #expect(query["AllowVideoStreamCopy"] == "true")
        #expect(query["AudioCodec"] == "aac")
        #expect(query["AllowAudioStreamCopy"] == "true")
        // Never without a video bitrate: the server would encode a tiny picture.
        #expect(query["VideoBitrate"] == "200000000")
        #expect(query["MaxWidth"] == "1920")
    }

    @Test(arguments: [("truehd", "Dolby TrueHD + Dolby Atmos", 8), ("dts", "DTS-HD MA", 6), ("eac3", nil, 6)])
    func onlyTheAudioIsConvertedAndLosslessly(codec: String, profile: String?, channels: Int) {
        let media = Self.media(audio: [Self.audio(1, codec, profile: profile, channels: channels, isDefault: true)])
        let decision = Self.decide(media)
        #expect(decision.method == .audioTranscode)
        #expect(decision.reasons == [.audioCodec])
        #expect(decision.videoTarget == nil)
        #expect(decision.audioTarget == .init(codec: "flac", channels: channels, bitrate: nil))
        #expect(!decision.notes.contains(.audioLossy) && !decision.notes.contains(.audioDownmixed))
        let query = Self.query(decision, media)
        #expect(query["AllowVideoStreamCopy"] == "true")
        #expect(query["AudioCodec"] == "flac")
        #expect(query["AudioStreamIndex"] == "1")
        #expect(query["TranscodingMaxAudioChannels"] == String(channels))
    }

    @Test func objectAudioIsNotedWhenItsObjectsAreNotPlayed() {
        let media = Self.media(audio: [Self.audio(1, "truehd", channels: 8, spatial: "DolbyAtmos")])
        #expect(Self.decide(media).notes.contains(.objectAudioNotRendered))
    }

    @Test func aDTSCoreDecoderIsNotEnoughForDTSHD() {
        var capabilities = Self.headset
        capabilities.audio.append(.init(codec: "dts", maxChannels: 6))
        let master = Self.media(audio: [Self.audio(1, "dts", profile: "DTS-HD MA", channels: 6)])
        #expect(Self.decide(master, PlaybackChoice(), capabilities).method == .audioTranscode)
        let core = Self.media(audio: [Self.audio(1, "dts", profile: "DTS", channels: 6)])
        #expect(Self.decide(core, PlaybackChoice(), capabilities).method == .directPlay)
    }

    @Test func tooManyChannelsForTheDecoderIsConvertedNotDropped() {
        var capabilities = Self.headset
        capabilities.audio = [.init(codec: "aac", maxChannels: 2), .init(codec: "flac", maxChannels: 8)]
        let decision = Self.decide(Self.media(audio: [Self.audio(1, "aac", channels: 6)]), PlaybackChoice(), capabilities)
        #expect(decision.reasons == [.audioChannels])
        #expect(decision.audioTarget?.channels == 6)
    }

    @Test func theDefaultTrackIsKeptOverADecodableLesserOne() {
        let media = Self.media(audio: [Self.audio(1, "truehd", channels: 8, isDefault: true), Self.audio(2, "aac")])
        let decision = Self.decide(media)
        #expect(decision.audio?.index == 1)
        #expect(decision.method == .audioTranscode)
    }

    @Test func theTrackIsChosenByRequestThenLanguageThenDefault() {
        let tracks = [Self.audio(1, "aac", language: "eng", isDefault: true), Self.audio(2, "aac", language: "fra"),
                      Self.audio(3, "aac", language: "jpn")]
        #expect(PlaybackPlanner.selectAudio(tracks, index: nil, language: "")?.index == 1)
        #expect(PlaybackPlanner.selectAudio(tracks, index: nil, language: "fra")?.index == 2)
        #expect(PlaybackPlanner.selectAudio(tracks, index: 3, language: "fra")?.index == 3)
        #expect(PlaybackPlanner.selectAudio(tracks, index: 9, language: "deu")?.index == 1)
        let media = Self.media(audio: tracks)
        #expect(Self.decide(media, PlaybackChoice(audioLanguage: "jpn")).audioOrdinal == 2)
        #expect(Self.decide(media, PlaybackChoice(audioLanguage: "jpn")).method == .directPlay)
    }

    @Test(arguments: [
        (video("h264", depth: 10), ConversionReason.videoBitDepth),
        (video("h264", pixel: "yuv444p"), .videoChroma),
        (video("vc1"), .videoCodec),
        (video("h264", width: 7680, height: 4320), .videoSize),
        (video("hevc", depth: 10, range: "DOVI"), .videoRange),
    ])
    func anUndecodablePictureIsConvertedWithItsReason(picture: MediaDescription.Video, reason: ConversionReason) {
        let media = Self.media(video: picture)
        let decision = Self.decide(media)
        #expect(decision.method == .videoTranscode)
        #expect(decision.reasons == [reason])
        // The audio it can play is left alone.
        #expect(decision.audioTarget == nil)
        let query = Self.query(decision, media)
        #expect(query["AllowVideoStreamCopy"] == "false")
        #expect(query["VideoCodec"] == "h264")
        #expect(query["AllowAudioStreamCopy"] == "true")
        #expect(Int(query["VideoBitrate"] ?? "")! >= 12_000_000)
        #expect(Int(query["MaxWidth"] ?? "")! <= 4096)
    }

    @Test func hdrIsPlayedAsItIsAndSaidSo() {
        let base = Self.decide(Self.media(video: Self.video(depth: 10, range: "DOVIWithHDR10")))
        #expect(base.method == .directPlay)
        #expect(base.notes == [.dolbyVisionBaseLayer, .hdrOnSDRDisplay])
        var capable = Self.headset
        capable.dolbyVision = [5, 8]
        capable.hdrDisplay = true
        let dolby = Self.decide(Self.media(video: Self.video(depth: 10, range: "DOVI")), PlaybackChoice(), capable)
        #expect(dolby.method == .directPlay)
        #expect(dolby.notes.isEmpty)
    }

    @Test func aChosenCapKeepsALossyTrackAndSaysWhatItConverts() {
        let media = Self.media(audio: [Self.audio(1, "aac", channels: 6)], bitrate: 60_000_000)
        let decision = Self.decide(media, PlaybackChoice(quality: .mbps10))
        #expect(decision.method == .videoTranscode)
        #expect(decision.reasons == [.bitrateCap])
        #expect(decision.audioTarget == nil)
        #expect(Self.query(decision, media)["VideoBitrate"] == "9360000")

        let lossless = Self.media(audio: [Self.audio(1, "flac", channels: 6)], bitrate: 60_000_000)
        let capped = Self.decide(lossless, PlaybackChoice(quality: .mbps10))
        #expect(capped.audioTarget == .init(codec: "aac", channels: 6, bitrate: 384_000))
        #expect(capped.notes.contains(.audioLossy))
        // Under a cap the source already fits, nothing changes.
        #expect(Self.decide(Self.media(bitrate: 4_000_000), PlaybackChoice(quality: .mbps10)).method == .directPlay)
    }

    @Test func pictureSubtitlesAreBurnedInOnlyWhenChosen() {
        let media = Self.media(subtitles: [.init(index: 2, codec: "PGSSUB"), .init(index: 3, codec: "subrip")])
        #expect(Self.decide(media).method == .directPlay)
        #expect(Self.decide(media, PlaybackChoice(subtitleIndex: 3)).method == .directPlay)
        let decision = Self.decide(media, PlaybackChoice(subtitleIndex: 2))
        #expect(decision.method == .videoTranscode)
        #expect(decision.reasons == [.subtitleBurnIn])
        let query = Self.query(decision, media)
        #expect(query["SubtitleStreamIndex"] == "2")
        #expect(query["SubtitleMethod"] == "Encode")
    }

    @Test func aFailedPlaybackStepsUpOneConversionAtATime() {
        #expect(Self.decide(Self.media(), PlaybackChoice(forceRemux: true)).method == .remux)
        let audio = Self.decide(Self.media(), PlaybackChoice(forceAudioConversion: true))
        #expect(audio.method == .audioTranscode && audio.reasons == [.playbackFailed])
        #expect(Self.decide(Self.media(), PlaybackChoice(forceVideoConversion: true)).method == .videoTranscode)
    }

    @Test func aRemuxConvertsOnlyWhatCannotBeCarried() {
        let vorbis = Self.decide(Self.media("asf", audio: [Self.audio(1, "vorbis")]))
        #expect(vorbis.method == .audioTranscode)
        #expect(vorbis.reasons == [.container, .audioNotRemuxable])
        // MPEG-4 Part 2 decodes here but can't go into HLS.
        let old = Self.decide(Self.media("asf", video: Self.video("mpeg4", width: 720, height: 480)))
        #expect(old.method == .videoTranscode)
        #expect(old.reasons == [.container, .videoNotRemuxable])
    }

    @Test func withoutCapabilitiesTheFileIsAssumedToPlay() {
        let media = Self.media("m2ts", video: Self.video("vc1"), audio: [Self.audio(1, "truehd", channels: 8)])
        #expect(Self.decide(media, PlaybackChoice(), nil).method == .directPlay)
    }
}

extension QuestPlaybackTests {
    @Test func thePlanSaysWhatIsPlayedAndWhatIsConverted() async throws {
        let item = """
        {"Id":"\(Self.item)","Name":"Film","RunTimeTicks":600000000,"UserData":{},
         "MediaSources":[{"Id":"src1","Container":"mkv","Bitrate":25000000,"MediaStreams":[
           {"Type":"Video","Index":0,"Codec":"hevc","Width":1920,"Height":1080,"BitDepth":10,"VideoRangeType":"SDR"},
           {"Type":"Audio","Index":1,"Codec":"dts","Profile":"DTS-HD MA","Channels":6,"Language":"eng","IsDefault":true},
           {"Type":"Audio","Index":2,"Codec":"aac","Channels":2,"Language":"fra"},
           {"Type":"Subtitle","Index":3,"Codec":"PGSSUB","Language":"eng"}]}]}
        """
        StubJellyfin.reset(item: item, spatial: .status(404))
        let capabilities = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PlaybackPlannerTests.headset))
        let plan = try await Self.playback(extra: ["capabilities": capabilities])
        #expect(plan["playMethod"] as? String == "Transcode")
        #expect(plan["audioIndex"] as? Int == 1)
        let streaming = try #require(plan["streaming"] as? [String: Any])
        #expect(streaming["method"] as? String == "audioTranscode")
        #expect(streaming["reasons"] as? [String] == ["audio_codec"])
        let audio = try #require(streaming["audio"] as? [String: Any])
        #expect(audio["converted"] as? Bool == true)
        #expect(audio["targetCodec"] as? String == "flac")
        let video = try #require(streaming["video"] as? [String: Any])
        #expect(video["converted"] as? Bool == false)
        let tracks = try #require(plan["audioTracks"] as? [[String: Any]])
        #expect(tracks.map { $0["supported"] as? Bool } == [false, true])
        #expect(tracks.map { $0["ordinal"] as? Int } == [0, 1])
        let subtitle = try #require((plan["subtitles"] as? [[String: Any]])?.first)
        #expect(subtitle["burnIn"] as? Bool == true && subtitle["playable"] as? Bool == false)

        let french = try await Self.playback(extra: ["capabilities": capabilities, "audioIndex": 2])
        #expect(french["playMethod"] as? String == "DirectPlay")
        #expect(french["audioOrdinal"] as? Int == 1)
    }
}

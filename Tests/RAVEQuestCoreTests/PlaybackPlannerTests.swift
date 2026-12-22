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

    @Test func losslessConversionNeverCostsChannels() {
        var capabilities = Self.headset
        capabilities.audio = [.init(codec: "aac", maxChannels: 8), .init(codec: "flac", maxChannels: 2)]
        let decision = Self.decide(Self.media(audio: [Self.audio(1, "truehd", channels: 8)]), PlaybackChoice(), capabilities)
        #expect(decision.audioTarget?.codec == "aac")
        #expect(decision.audioTarget?.channels == 8)
        #expect(decision.notes.contains(.audioLossy) && !decision.notes.contains(.audioDownmixed))
        // Stereo fits FLAC, so it stays lossless.
        let stereo = Self.decide(Self.media(audio: [Self.audio(1, "truehd")]), PlaybackChoice(), capabilities)
        #expect(stereo.audioTarget?.codec == "flac")
        // Where nothing keeps them all, the reply says so.
        capabilities.audio = [.init(codec: "aac", maxChannels: 2)]
        let downmixed = Self.decide(Self.media(audio: [Self.audio(1, "truehd", channels: 6)]), PlaybackChoice(), capabilities)
        #expect(downmixed.notes.contains(.audioDownmixed))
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
        // An HDR picture is asked for as HEVC; H.264 only where the server has no HEVC encoder.
        let hdr = picture.rangeType != "SDR"
        #expect(query["VideoCodec"] == (hdr ? "hevc,h264" : "h264"))
        #expect(query["hevc-rangetype"] == (hdr ? "SDR,HDR10,HLG" : nil))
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

        // Under a cap the source already fits, nothing changes.
        #expect(Self.decide(Self.media(bitrate: 4_000_000), PlaybackChoice(quality: .mbps10)).method == .directPlay)
    }

    /// The headset as measured (Quest 3): AC-3 and E-AC-3 decode to 5.1 and a
    /// JOC track to 12 channels; no TrueHD, DTS or ALAC decoder.
    static let quest3 = DeviceCapabilities(
        containers: ["mp4", "mkv", "webm", "ts", "avi"],
        video: [.init(codec: "h264", maxBitDepth: 8, maxWidth: 8192, maxHeight: 8192),
                .init(codec: "hevc", maxBitDepth: 10, maxWidth: 8192, maxHeight: 8192),
                .init(codec: "av1", maxBitDepth: 10, maxWidth: 8192, maxHeight: 8192)],
        audio: [.init(codec: "aac", maxChannels: 8), .init(codec: "ac3", maxChannels: 6),
                .init(codec: "eac3", maxChannels: 6), .init(codec: "flac", maxChannels: 8),
                .init(codec: "opus", maxChannels: 8), .init(codec: "pcm", maxChannels: 8),
                .init(codec: "vorbis", maxChannels: 8)],
        dolbyVision: [5, 8], hdrDisplay: false)

    static func onQuest(_ media: MediaDescription, _ choice: PlaybackChoice = PlaybackChoice()) -> PlaybackDecision {
        decide(media, choice, quest3)
    }

    @Test(arguments: [("ac3", nil, 6), ("eac3", nil, 6), ("eac3", "DolbyAtmos", 6), ("eac3", "DolbyAtmos", 8)])
    func dolbyTracksPlayAsTheyAreOnQuest(codec: String, spatial: String?, channels: Int) {
        let decision = Self.onQuest(Self.media(audio: [Self.audio(1, codec, channels: channels, spatial: spatial)]))
        #expect(decision.method == .directPlay)
        #expect(decision.notes == (spatial == nil ? [] : [.objectAudioNotRendered]))
    }

    @Test(arguments: [("truehd", nil, 8), ("dts", "DTS-HD MA", 6), ("dts", "DTS", 6), ("alac", nil, 6)])
    func whatQuestCannotDecodeIsConvertedLosslessly(codec: String, profile: String?, channels: Int) {
        let decision = Self.onQuest(Self.media(audio: [Self.audio(1, codec, profile: profile, channels: channels)]))
        #expect(decision.method == .audioTranscode)
        #expect(decision.audioTarget == .init(codec: "flac", channels: channels, bitrate: nil))
    }

    @Test(arguments: [LibraryStreamQuality.mbps40, .mbps30, .mbps20, .mbps10])
    func aCapWithRoomKeepsTheSoundLossless(quality: LibraryStreamQuality) {
        for (codec, profile, channels) in [("truehd", nil, 8), ("dts", "DTS-HD MA", 6), ("dts", "DTS", 6), ("alac", nil, 8)]
            as [(String, String?, Int)] {
            let media = Self.media(audio: [Self.audio(1, codec, profile: profile, channels: channels)], bitrate: 80_000_000)
            let decision = Self.onQuest(media, PlaybackChoice(quality: quality))
            #expect(decision.audioTarget == .init(codec: "flac", channels: channels, bitrate: nil), "\(codec) at \(quality)")
            #expect(!decision.notes.contains(.audioLossy) && !decision.notes.contains(.audioDownmixed))
            // The picture gives up the bits the sound takes.
            let video = Int(Self.query(decision, media)["VideoBitrate"] ?? "")!
            #expect(video >= PlaybackPlanner.minimumVideoBitrate(quality))
            #expect(video <= quality.maxBitrate! - 640_000)
        }
    }

    @Test func theSmallerPictureBesideLosslessSoundIsSaid() {
        var media = Self.media(audio: [Self.audio(1, "truehd", channels: 8)], bitrate: 80_000_000)
        media.video?.width = 1920
        media.video?.height = 1080
        let low = Self.onQuest(media, PlaybackChoice(quality: .mbps10))
        #expect(low.audioTarget?.codec == "flac")
        #expect(low.videoTarget?.maxWidth == 1280 && low.videoTarget?.maxHeight == 720)
        #expect(low.notes.contains(.videoDownscaled))
        let high = Self.onQuest(media, PlaybackChoice(quality: .mbps20))
        #expect(high.videoTarget?.maxWidth == 1920 && !high.notes.contains(.videoDownscaled))
    }

    @Test func aLosslessTrackThatFitsACapIsCopiedUntouched() {
        let media = Self.media(audio: [Self.audio(1, "flac", channels: 6)], bitrate: 60_000_000)
        let decision = Self.onQuest(media, PlaybackChoice(quality: .mbps10))
        #expect(decision.method == .videoTranscode)
        #expect(decision.audioTarget == nil)
        #expect(Self.query(decision, media)["AllowAudioStreamCopy"] == "true")
        // 10 Mbps less six channels of 24-bit 48 kHz FLAC.
        let flacBits: Int = 4_147_200
        #expect(Self.query(decision, media)["VideoBitrate"] == String(10_000_000 - flacBits))
    }

    @Test func theSourcesOwnBitrateDecidesWhatFits() {
        var track = Self.audio(1, "truehd", channels: 8)
        track.bitrate = 3_000_000
        let media = Self.media(audio: [track], bitrate: 80_000_000)
        let decision = Self.onQuest(media, PlaybackChoice(quality: .mbps10))
        #expect(decision.audioTarget?.codec == "flac")
        #expect(Self.query(decision, media)["VideoBitrate"] == "7000000")
        track.bitrate = 9_000_000
        #expect(Self.onQuest(Self.media(audio: [track], bitrate: 80_000_000), PlaybackChoice(quality: .mbps10))
            .audioTarget?.codec == "aac")
    }

    @Test func aCapWithoutRoomEncodesAndSaysSo() {
        let media = Self.media(audio: [Self.audio(1, "truehd", channels: 8)], bitrate: 80_000_000)
        let decision = Self.onQuest(media, PlaybackChoice(quality: .mbps4))
        #expect(decision.audioTarget?.codec == "aac")
        #expect(decision.notes.contains(.audioLossy))
        // Stereo still fits.
        let stereo = Self.media(audio: [Self.audio(1, "flac")], bitrate: 80_000_000)
        let small = Self.onQuest(stereo, PlaybackChoice(quality: .mbps4))
        #expect(small.audioTarget == nil && !small.notes.contains(.audioLossy))
    }

    static func withObjects(_ first: MediaDescription.Audio, language: String = "eng") -> MediaDescription {
        media(audio: [first, audio(2, "eac3", channels: 6, language: language, spatial: "DolbyAtmos")],
              bitrate: 80_000_000)
    }

    @Test func anObjectTrackIsPlayedRatherThanALossyConversion() {
        let lossless = Self.withObjects(Self.audio(1, "truehd", channels: 8, isDefault: true))
        let low = Self.onQuest(lossless, PlaybackChoice(quality: .mbps4))
        #expect(low.audio?.index == 2 && low.substitutedAudio == 1)
        #expect(low.audioTarget == nil && low.audioOrdinal == 1)
        #expect(!low.notes.contains(.audioLossy))
        // A lossless conversion costs nothing, so the default stays.
        for quality in [LibraryStreamQuality.auto, .mbps20] {
            let high = Self.onQuest(lossless, PlaybackChoice(quality: quality))
            #expect(high.audio?.index == 1 && high.substitutedAudio == nil, "\(quality)")
        }
        // Neither another language nor a picked track is swapped.
        #expect(Self.onQuest(Self.withObjects(Self.audio(1, "truehd", channels: 8, isDefault: true), language: "fra"),
                             PlaybackChoice(quality: .mbps4)).audio?.index == 1)
        #expect(Self.onQuest(lossless, PlaybackChoice(quality: .mbps4, audioIndex: 1)).audio?.index == 1)
        #expect(Self.onQuest(lossless, PlaybackChoice(quality: .mbps4, forceAudioConversion: true)).audio?.index == 1)
    }

    @Test func convertingAnObjectTrackSaysItsRenderingIsLost() {
        let media = Self.media(audio: [Self.audio(1, "eac3", channels: 6, spatial: "DolbyAtmos")])
        let decision = Self.onQuest(media, PlaybackChoice(forceAudioConversion: true))
        #expect(decision.audioTarget?.channels == 6)
        #expect(decision.notes.contains(.audioDownmixed))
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
    static func stashFilter() throws -> [String: Any] {
        let body = try #require(StubJellyfin.requests.last?.body.data(using: .utf8))
        let request = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let variables = try #require(request["variables"] as? [String: Any])
        return try #require(variables["filter"] as? [String: Any])
    }

    static let filmItem = """
    {"Id":"\(item)","Name":"Film","RunTimeTicks":600000000,"UserData":{},"Video3DFormat":"HalfSideBySide",
     "Chapters":[{"Name":"One","StartPositionTicks":0},{"Name":"Two","StartPositionTicks":300000000}],
     "MediaSources":[{"Id":"src1","Container":"mkv","Bitrate":60000000,"Size":450000000,"MediaStreams":[
       {"Type":"Video","Index":0,"Codec":"hevc","Profile":"Main 10","Width":3840,"Height":2160,"BitDepth":10,
        "VideoRangeType":"DOVIWithHDR10","DvProfile":8,"RealFrameRate":23.976},
       {"Type":"Audio","Index":1,"Codec":"truehd","Channels":8,"ChannelLayout":"7.1","SampleRate":48000,
        "Language":"eng","IsDefault":true,"AudioSpatialFormat":"DolbyAtmos"},
       {"Type":"Subtitle","Index":2,"Codec":"subrip","Language":"eng"}]}]}
    """

    @Test func mediaInfoDescribesTheSourceAndEveryLevel() async throws {
        StubJellyfin.reset(item: Self.filmItem, spatial: .status(404))
        let capabilities = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PlaybackPlannerTests.headset))
        let info = try await Self.call(["operation": "mediaInfo", "server": Self.server, "userID": Self.user,
                                        "itemID": Self.item, "capabilities": capabilities])
        #expect(info["container"] as? String == "mkv")
        #expect(info["sizeBytes"] as? Int == 450_000_000)
        let video = try #require(info["video"] as? [String: Any])
        #expect(video["dolbyVisionProfile"] as? Int == 8)
        #expect(video["frameRate"] as? Double == 23.976)
        #expect(video["stereo"] as? String == "HalfSideBySide")
        let audio = try #require((info["audioTracks"] as? [[String: Any]])?.first)
        #expect(audio["layout"] as? String == "7.1")
        #expect(audio["spatialFormat"] as? String == "DolbyAtmos")
        #expect((info["chapters"] as? [[String: Any]])?.map { $0["start"] as? Double } == [0, 30])
        #expect((info["streaming"] as? [String: Any])?["method"] as? String == "audioTranscode")
        let levels = try #require(info["levels"] as? [[String: Any]])
        #expect(levels.map { $0["quality"] as? String } == LibraryStreamQuality.allCases.map(\.rawValue))
        let capped = try #require(levels.first { $0["quality"] as? String == "mbps10" })
        #expect(capped["method"] as? String == "videoTranscode")
        #expect((capped["notes"] as? [String])?.contains("hdr_converted_to_sdr") == true)
        // Nothing was started on the server.
        #expect(StubJellyfin.requestedPaths == ["/Users/\(Self.user)/Items/\(Self.item)"])
    }

    @Test func theServersOwnAccountOfAStreamIsReadBack() async throws {
        let sessions = """
        [{"DeviceId":"d"},{"TranscodingInfo":{"IsVideoDirect":true,"IsAudioDirect":false,"VideoCodec":"hevc",
          "AudioCodec":"flac","AudioChannels":8,"Bitrate":30000000,"TranscodeReasons":["AudioCodecNotSupported"]}}]
        """
        StubJellyfin.reset(item: nil, spatial: .status(404), routes: ["GET /Sessions": .json(sessions)])
        let reply = try await Self.call(["operation": "transcodingInfo", "server": Self.server, "userID": Self.user,
                                         "authorization": "MediaBrowser DeviceId=\"abc-1\", Token=\"t\""])
        let info = try #require(reply["transcoding"] as? [String: Any])
        #expect(info["videoDirect"] as? Bool == true)
        #expect(info["audioDirect"] as? Bool == false)
        #expect(info["reasons"] as? [String] == ["AudioCodecNotSupported"])
        #expect(StubJellyfin.requests.first?.query["deviceId"] == "abc-1")

        StubJellyfin.reset(item: nil, spatial: .status(404), routes: ["GET /Sessions": .json("[]")])
        let idle = try await Self.call(["operation": "transcodingInfo", "server": Self.server, "userID": Self.user,
                                        "deviceID": "abc-1"])
        #expect(idle["transcoding"] is NSNull)
    }

    @Test func aSpatialVideoCanBePlayedFlatInstead() async throws {
        StubJellyfin.reset(item: Self.itemJSON(codec: "hevc", container: Self.mp4Containers),
                           spatial: .json(Self.spatialJSON(format: nil)))
        let plan = try await Self.playback(extra: ["flat": true])
        #expect(plan["spatialVideo"] == nil)
        #expect(plan["playMethod"] as? String == "DirectPlay")
        #expect(!StubJellyfin.requestedPaths.contains("/Spatial/\(Self.item)"))
    }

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

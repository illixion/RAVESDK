import Foundation
import RAVEMediaCore

/// Chooses how a title reaches this device, from what the device can really
/// demux, decode and show: the file itself first, then a lossless remux, then
/// the narrowest conversion (the audio alone, before the picture). Nothing is
/// dropped or reduced without a reason or a note saying so.

/// What this device can demux, decode and show, as its platform reports it.
struct DeviceCapabilities: Codable, Sendable, Equatable {
    struct Video: Codable, Sendable, Equatable {
        /// Jellyfin's codec name: h264, hevc, vp9, av1, mpeg2video…
        var codec: String
        var maxBitDepth: Int
        var maxWidth: Int
        var maxHeight: Int
    }
    typealias Audio = LibraryAudioDecoder
    /// Containers the player reads: mp4, mkv, webm, ts, mpegps, avi…
    var containers: [String]
    var video: [Video]
    var audio: [Audio]
    /// Dolby Vision profiles with a decoder.
    var dolbyVision: [Int]?
    var hdrDisplay: Bool?
}

/// A file, as far as the choice depends on it.
struct MediaDescription: Sendable, Equatable {
    struct Video: Sendable, Equatable {
        var codec: String
        var width = 0
        var height = 0
        var bitDepth: Int?
        var pixelFormat: String?
        /// Jellyfin's VideoRangeType: SDR, HDR10, HLG, DOVI, DOVIWithHDR10…
        var rangeType = "SDR"
        var bitrate: Int?
        /// Frames a second, where the server says.
        var frameRate = 0.0
    }
    typealias Audio = LibraryAudioStream
    struct Subtitle: Sendable, Equatable {
        var index: Int
        var codec: String

        /// Pictures, not text: only the server can put them on the video.
        var isImage: Bool {
            ["pgssub", "pgs", "hdmv_pgs_subtitle", "dvdsub", "dvd_subtitle", "vobsub", "dvbsub", "dvb_subtitle", "xsub"]
                .contains(codec.lowercased())
        }
        var isText: Bool {
            ["srt", "subrip", "vtt", "webvtt", "ass", "ssa", "mov_text", "tx3g"].contains(codec.lowercased())
        }
    }
    var container = ""
    var bitrate: Int?
    var video: Video?
    var audio: [Audio] = []
    var subtitles: [Subtitle] = []
}

struct PlaybackChoice: Sendable {
    var quality = LibraryStreamQuality.auto
    var audioIndex: Int?
    var audioLanguage = ""
    var audioPreference = LibraryAudioPreference.automatic
    /// The link's measured throughput in bits a second; nil until something
    /// has been loaded over it.
    var linkBitrate: Int?
    /// A chosen subtitle track; only a picture track changes the plan.
    var subtitleIndex: Int?
    /// Set by the player after the plan it was given failed to play.
    var forceRemux = false
    var forceAudioConversion = false
    var forceVideoConversion = false
}

enum PlaybackMethod: String, Sendable { case directPlay, remux, audioTranscode, videoTranscode }

/// Why the file isn't played as it is.
enum ConversionReason: String, Sendable {
    case container, videoCodec = "video_codec", videoBitDepth = "video_bit_depth", videoChroma = "video_chroma"
    case videoSize = "video_size", videoRange = "video_range", videoNotRemuxable = "video_not_remuxable"
    case audioCodec = "audio_codec", audioChannels = "audio_channels", audioExternal = "audio_external"
    case audioNotRemuxable = "audio_not_remuxable", audioPreference = "audio_preference"
    case bitrateCap = "bitrate_cap", subtitleBurnIn = "subtitle_burn_in", playbackFailed = "playback_failed"
    case spatialVideo = "spatial_video"
}

/// What differs from the file as it was made, whether or not it is converted.
enum PlaybackNote: String, Sendable {
    case objectAudioNotRendered = "object_audio_not_rendered", dolbyVisionBaseLayer = "dolby_vision_base_layer"
    case hdrOnSDRDisplay = "hdr_on_sdr_display", hdrConvertedToSDR = "hdr_converted_to_sdr"
    case audioLossy = "audio_lossy", audioDownmixed = "audio_downmixed", videoDownscaled = "video_downscaled"
    /// A server that can't encode HEVC would send the picture smaller.
    case videoMayDownscale = "video_may_downscale"
    /// The sound was made smaller because the link can't carry it.
    case audioNetwork = "audio_network"
    /// The sound asked for isn't what plays; the decision says why.
    case audioFormatUnavailable = "audio_format_unavailable"
}

struct PlaybackDecision: Sendable {
    struct VideoTarget: Sendable, Equatable {
        var codec: String
        /// The size asked for: the source's, within what the decoder takes.
        var maxWidth: Int
        var maxHeight: Int
        /// Video alone; the sound comes on top.
        var bitrate: Int
        /// The size expected to arrive: Jellyfin shrinks a picture encoded
        /// below a bitrate of its own choosing, whatever size is asked.
        var width: Int
        var height: Int
        /// What a server that can't encode HEVC sends instead, when smaller.
        var h264Width: Int?
        var h264Height: Int?
    }
    typealias AudioTarget = LibraryAudioTarget
    var method: PlaybackMethod
    var audio: MediaDescription.Audio?
    /// The audio track's place among the file's own audio tracks, for the player to select.
    var audioOrdinal: Int?
    /// Nil when the picture is untouched.
    var videoTarget: VideoTarget?
    /// Nil when the audio is untouched.
    var audioTarget: AudioTarget?
    var segmentContainer = "mp4"
    var burnSubtitleIndex: Int?
    /// The track the file's default or language would have played, when
    /// another one does (a preference, a poor link, or an object track the
    /// headset decodes itself rather than converting with loss).
    var substitutedAudio: Int?
    /// What the sound costs as sent, bits a second.
    var audioBitrate: Int?
    /// Why the preference isn't what plays.
    var preferenceReason: LibraryAudioPreferenceReason?
    var reasons: [ConversionReason] = []
    var notes: [PlaybackNote] = []
}

enum PlaybackPlanner {
    /// What the server can put into HLS segments without re-encoding, and the player read back.
    private static let remuxableVideo: Set<String> = ["h264", "hevc", "av1", "vp9", "mpeg2video"]
    static func containerName(_ name: String) -> String {
        switch name {
        case "mov", "mp4", "m4a", "m4v", "3gp", "3g2", "mj2": "mp4"
        case "matroska": "mkv"
        case "mpegts": "ts"
        case "mpg", "mpeg", "vob": "mpegps"
        default: name
        }
    }

    static func videoCodecName(_ codec: String) -> String {
        switch codec.lowercased() {
        case "avc": "h264"
        case "h265": "hevc"
        case let other: other
        }
    }

    /// Why this device can't decode a track as it is; nil when it can.
    static func audioProblem(_ track: MediaDescription.Audio, _ capabilities: DeviceCapabilities?) -> ConversionReason? {
        switch LibraryAudioPlanner.problem(track, decoders: capabilities?.audio) {
        case nil: nil
        case .codec: .audioCodec
        case .channels: .audioChannels
        }
    }

    private static func videoProblems(_ video: MediaDescription.Video, _ capabilities: DeviceCapabilities?) -> [ConversionReason] {
        guard let capabilities else { return [] }
        var problems: [ConversionReason] = []
        let decoders = capabilities.video.filter { $0.codec == videoCodecName(video.codec) }
        if decoders.isEmpty { return [.videoCodec] }
        let format = video.pixelFormat?.lowercased() ?? ""
        if format.contains("422") || format.contains("444") { problems.append(.videoChroma) }
        let depth = video.bitDepth ?? (format.contains("10") ? 10 : format.contains("12") ? 12 : 8)
        if !decoders.contains(where: { $0.maxBitDepth >= depth }) { problems.append(.videoBitDepth) }
        let fits = decoders.contains {
            (video.width <= $0.maxWidth && video.height <= $0.maxHeight)
                || (video.width <= $0.maxHeight && video.height <= $0.maxWidth)
        }
        if !fits { problems.append(.videoSize) }
        // Profile 5 has no picture a non-Dolby decoder can show.
        if video.rangeType == "DOVI", capabilities.dolbyVision?.contains(5) != true { problems.append(.videoRange) }
        return problems
    }

    /// The asked-for track, else the preferred language, else the file's default.
    static func selectAudio(_ tracks: [MediaDescription.Audio], index: Int?, language: String) -> MediaDescription.Audio? {
        LibraryAudioPlanner.select(tracks, index: index, language: language)
    }

    static func decide(_ media: MediaDescription, capabilities: DeviceCapabilities?,
                       choice: PlaybackChoice) -> PlaybackDecision {
        // The sound is chosen by the rules every player shares (`LibraryAudioPlanner`);
        // what it would cost, and what the picture does beside it, is this device's.
        let plan = LibraryAudioPlanner.plan(
            media.audio, preference: choice.audioPreference, index: choice.audioIndex,
            language: choice.audioLanguage, quality: choice.quality, linkBitrate: choice.linkBitrate,
            decoders: capabilities?.audio, forcedConversion: choice.forceAudioConversion
        ) { track, form, viaServer in
            let decision = decide(media, audio: track, form: form, viaServer: viaServer,
                                  capabilities: capabilities, choice: choice)
            return (decision.audioTarget, videoBitrate(decision, media: media, sound: decision.audioBitrate ?? 0))
        }
        var decision = decide(media, audio: plan?.stream, form: plan?.form ?? .faithful,
                              viaServer: plan?.needsServer ?? false, capabilities: capabilities, choice: choice)
        guard let plan else { return decision }
        if plan.isReducedForNetwork { decision.notes.append(.audioNetwork) }
        if let original = plan.replaced, let audio = decision.audio {
            decision.substitutedAudio = original.index
            // Another track can lose as much as a conversion does; say so too.
            if original.isLossless, !audio.isLossless { add(.audioLossy, to: &decision) }
            if !audio.isJOC, audio.channels < original.channels { add(.audioDownmixed, to: &decision) }
        }
        if let reason = plan.reason {
            decision.preferenceReason = reason
            add(.audioFormatUnavailable, to: &decision)
        }
        return decision
    }

    private static func add(_ note: PlaybackNote, to decision: inout PlaybackDecision) {
        if !decision.notes.contains(note) { decision.notes.append(note) }
    }

    /// The video's share of the stream, bits a second.
    private static func videoBitrate(_ decision: PlaybackDecision, media: MediaDescription, sound: Int) -> Int {
        decision.videoTarget?.bitrate ?? media.video?.bitrate ?? max(0, (media.bitrate ?? 0) - sound)
    }

    private static func decide(_ media: MediaDescription, audio: MediaDescription.Audio?, form: LibrarySoundForm,
                               viaServer: Bool = false, capabilities: DeviceCapabilities?,
                               choice: PlaybackChoice) -> PlaybackDecision {
        let video = media.video
        let burn = choice.subtitleIndex.flatMap { index in
            media.subtitles.first { $0.index == index && $0.isImage }?.index
        }

        var container: [ConversionReason] = []
        if let capabilities, !media.container.isEmpty,
           !media.container.lowercased().split(separator: ",").contains(where: {
               capabilities.containers.contains(containerName(String($0)))
           }) {
            container.append(.container)
        }
        if choice.forceRemux { container.append(.playbackFailed) }
        if audio?.isExternal == true { container.append(.audioExternal) }
        if viaServer { container.append(.bitrateCap) }

        var picture = video.map { videoProblems($0, capabilities) } ?? []
        // A level is a video bitrate, so it is the video it has to hold back.
        let capped = choice.quality.caps(sourceBitrate: video?.bitrate ?? media.bitrate)
        if capped { picture.append(.bitrateCap) }
        if burn != nil { picture.append(.subtitleBurnIn) }
        if choice.forceVideoConversion { picture.append(.playbackFailed) }

        var sound: [ConversionReason] = []
        if let audio, let problem = audioProblem(audio, capabilities) { sound.append(problem) }
        if choice.forceAudioConversion, audio != nil { sound.append(.playbackFailed) }
        if let audio, LibraryAudioPlanner.rejects(form, audio) {
            if case .ceiling = form { sound.append(.bitrateCap) } else { sound.append(.audioPreference) }
        }

        let converting = !(container.isEmpty && picture.isEmpty && sound.isEmpty)
        let sourceCodec = video.map { videoCodecName($0.codec) } ?? ""
        // A picture that can't go into HLS as it is has to be converted once anything else is.
        if converting, picture.isEmpty, video != nil, !remuxableVideo.contains(sourceCodec) {
            picture.append(.videoNotRemuxable)
        }
        let segments = picture.isEmpty && sourceCodec == "mpeg2video" ? "ts" : "mp4"

        var decision = PlaybackDecision(method: .directPlay, audio: audio)
        decision.audioOrdinal = audio.flatMap { track in
            media.audio.filter { !$0.isExternal }.firstIndex { $0.index == track.index }
        }
        decision.segmentContainer = segments
        decision.burnSubtitleIndex = burn

        if converting, let audio {
            let carried = segments == "ts" ? LibraryAudioPlanner.transportStreamCodecs
                : LibraryAudioPlanner.fragmentedMP4Codecs
            if !sound.isEmpty || !carried.contains(audio.codec.lowercased()) {
                decision.audioTarget = LibraryAudioPlanner.convertedTarget(
                    audio, form: form, decoders: capabilities?.audio, transportStream: segments == "ts")
                if sound.isEmpty { sound.append(.audioNotRemuxable) }
            }
        }
        decision.audioBitrate = audio.map { LibraryAudioPlanner.sentBitrate($0, target: decision.audioTarget) }
        if !picture.isEmpty, let video {
            decision.videoTarget = videoTarget(video, media: media, capabilities: capabilities,
                                               quality: capped ? choice.quality : nil)
        }

        decision.method = !picture.isEmpty ? .videoTranscode : !sound.isEmpty ? .audioTranscode
            : converting ? .remux : .directPlay
        decision.reasons = (container + picture + sound).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        decision.notes = notes(media, decision, capabilities: capabilities)
        return decision
    }

    private static func videoTarget(_ video: MediaDescription.Video, media: MediaDescription,
                                    capabilities: DeviceCapabilities?,
                                    quality: LibraryStreamQuality?) -> PlaybackDecision.VideoTarget {
        // HEVC where the headset decodes it: an HDR picture needs its ten
        // bits, and Jellyfin keeps more of any picture's size in it.
        let depth = isHDR(video.rangeType) ? 10 : 8
        let hevc = capabilities.map { device in
            device.video.contains { $0.codec == "hevc" && $0.maxBitDepth >= depth }
        } ?? isHDR(video.rangeType)
        let codec = hevc ? "hevc" : "h264"
        let decoder = capabilities?.video.filter { $0.codec == codec }
        var width = video.width > 0 ? video.width : 3840
        var height = video.height > 0 ? video.height : 2160
        width = min(width, decoder?.map(\.maxWidth).max() ?? width)
        height = min(height, decoder?.map(\.maxHeight).max() ?? height)
        let source = video.bitrate ?? media.bitrate ?? 0
        let bitrate: Int
        if let cap = quality?.videoBitrate {
            bitrate = cap
        } else {
            // No level was asked for: enough bits to stand in for the source.
            let efficient = ["hevc", "av1", "vp9"].contains(videoCodecName(video.codec))
            let pixels = width * height
            let floor = pixels > 2560 * 1440 ? 40_000_000 : pixels > 1920 * 1080 ? 24_000_000
                : pixels > 1280 * 720 ? 12_000_000 : pixels > 854 * 480 ? 6_000_000 : 3_000_000
            bitrate = min(80_000_000, max(floor, Int(Double(source) * (efficient ? 1.7 : 1.2))))
        }
        var target = PlaybackDecision.VideoTarget(codec: codec, maxWidth: width, maxHeight: height,
                                                  bitrate: bitrate, width: width, height: height)
        // At the source's own bitrate or above, the server leaves the size alone.
        if source <= 0 || bitrate < source {
            (target.width, target.height) = LibraryServerPicture.size(width: width, height: height, videoBitrate: bitrate,
                                                                    codec: codec, frameRate: video.frameRate)
            if codec == "hevc" {
                let fallback = LibraryServerPicture.size(width: width, height: height, videoBitrate: bitrate,
                                                          codec: "h264", frameRate: video.frameRate)
                if fallback.0 < target.width { (target.h264Width, target.h264Height) = (fallback.0, fallback.1) }
            }
        }
        return target
    }

    static func isHDR(_ rangeType: String) -> Bool {
        !["", "SDR", "Unknown"].contains(rangeType)
    }

    private static func notes(_ media: MediaDescription, _ decision: PlaybackDecision,
                              capabilities: DeviceCapabilities?) -> [PlaybackNote] {
        var notes: [PlaybackNote] = []
        if let audio = decision.audio {
            if audio.carriesObjects { notes.append(.objectAudioNotRendered) }
            if let target = decision.audioTarget {
                if target.codec == "aac" { notes.append(.audioLossy) }
                // The server converts a JOC track's 5.1 core alone, so the
                // headset's 12-channel rendering of it is lost.
                if target.channels < (audio.isJOC ? 12 : audio.channels) { notes.append(.audioDownmixed) }
            }
        }
        if let video = media.video {
            let range = video.rangeType
            let hdr = isHDR(range)
            if let target = decision.videoTarget {
                if hdr { notes.append(.hdrConvertedToSDR) }
                if target.width < video.width || target.height < video.height {
                    notes.append(.videoDownscaled)
                } else if let width = target.h264Width, width < video.width {
                    notes.append(.videoMayDownscale)
                }
            } else if let capabilities, hdr {
                if range.hasPrefix("DOVIWith"), capabilities.dolbyVision?.isEmpty != false {
                    notes.append(.dolbyVisionBaseLayer)
                }
                if capabilities.hdrDisplay == false { notes.append(.hdrOnSDRDisplay) }
            }
        }
        return notes
    }

    /// The stream parameters that ask Jellyfin for exactly this conversion.
    static func query(_ decision: PlaybackDecision, media: MediaDescription) -> [URLQueryItem] {
        var items: [URLQueryItem] = []
        func add(_ name: String, _ value: String) { items.append(URLQueryItem(name: name, value: value)) }
        add("SegmentContainer", decision.segmentContainer)
        if let target = decision.videoTarget {
            // H.264 stands in where the server doesn't encode HEVC.
            if target.codec == "hevc" {
                add("VideoCodec", "hevc,h264")
                add("hevc-rangetype", "SDR,HDR10,HLG")
            } else {
                add("VideoCodec", target.codec)
            }
            add("AllowVideoStreamCopy", "false")
            add("VideoBitrate", String(target.bitrate))
            add("MaxWidth", String(target.maxWidth))
            add("MaxHeight", String(target.maxHeight))
        } else if let video = media.video {
            add("VideoCodec", videoCodecName(video.codec))
            add("AllowVideoStreamCopy", "true")
            // A floor, so a server that declines to copy still keeps the picture:
            // without a video bitrate Jellyfin encodes it a few hundred pixels wide.
            add("VideoBitrate", "200000000")
            if video.width > 0, video.height > 0 {
                add("MaxWidth", String(video.width))
                add("MaxHeight", String(video.height))
            }
        }
        if let audio = decision.audio {
            add("AudioStreamIndex", String(audio.index))
            if let target = decision.audioTarget {
                add("AudioCodec", target.codec)
                add("AllowAudioStreamCopy", "false")
                add("TranscodingMaxAudioChannels", String(target.channels))
                if let bitrate = target.bitrate { add("AudioBitrate", String(bitrate)) }
            } else {
                add("AudioCodec", audio.codec.lowercased())
                add("AllowAudioStreamCopy", "true")
            }
        }
        if let index = decision.burnSubtitleIndex {
            add("SubtitleStreamIndex", String(index))
            add("SubtitleMethod", "Encode")
        }
        return items
    }
}

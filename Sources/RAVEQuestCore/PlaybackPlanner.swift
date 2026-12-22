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
    struct Audio: Codable, Sendable, Equatable {
        /// Jellyfin's codec name, with "dtshd" for the DTS-HD extensions and "pcm" for plain PCM.
        var codec: String
        var maxChannels: Int
    }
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
    }
    struct Audio: Sendable, Equatable {
        var index: Int
        var codec: String
        var profile: String?
        var channels = 2
        var language = ""
        var name = ""
        var isDefault = false
        var isExternal = false
        /// "DolbyAtmos" or "DTSX" when the track carries objects.
        var spatialFormat: String?
        /// Bits a second, sample rate and bits a sample, where the server says.
        var bitrate: Int?
        var sampleRate: Int?
        var bitDepth: Int?
    }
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
    case audioNotRemuxable = "audio_not_remuxable"
    case bitrateCap = "bitrate_cap", subtitleBurnIn = "subtitle_burn_in", playbackFailed = "playback_failed"
    case spatialVideo = "spatial_video"
}

/// What differs from the file as it was made, whether or not it is converted.
enum PlaybackNote: String, Sendable {
    case objectAudioNotRendered = "object_audio_not_rendered", dolbyVisionBaseLayer = "dolby_vision_base_layer"
    case hdrOnSDRDisplay = "hdr_on_sdr_display", hdrConvertedToSDR = "hdr_converted_to_sdr"
    case audioLossy = "audio_lossy", audioDownmixed = "audio_downmixed", videoDownscaled = "video_downscaled"
}

struct PlaybackDecision: Sendable {
    struct VideoTarget: Sendable, Equatable { var codec: String; var maxWidth: Int; var maxHeight: Int; var bitrate: Int }
    struct AudioTarget: Sendable, Equatable { var codec: String; var channels: Int; var bitrate: Int? }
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
    /// The track that would have played had converting it not cost quality:
    /// an object-audio E-AC-3 track the headset decodes itself plays instead.
    var substitutedAudio: Int?
    var reasons: [ConversionReason] = []
    var notes: [PlaybackNote] = []
}

enum PlaybackPlanner {
    /// What the server can put into HLS segments without re-encoding, and the player read back.
    private static let remuxableVideo: Set<String> = ["h264", "hevc", "av1", "vp9", "mpeg2video"]
    private static let remuxableAudio: Set<String> = ["aac", "ac3", "eac3", "mp3", "flac", "opus", "alac"]
    private static let transportAudio: Set<String> = ["aac", "ac3", "eac3", "mp3"]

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

    /// The decoder a track needs.
    static func audioDecoderName(_ track: MediaDescription.Audio) -> String {
        let codec = track.codec.lowercased()
        if codec == "dts", track.profile?.uppercased().contains("HD") == true { return "dtshd" }
        if ["pcm_s16le", "pcm_s16be", "pcm_s24le", "pcm_s32le", "pcm_f32le", "pcm_u8"].contains(codec) { return "pcm" }
        return codec
    }

    /// Whether the track carries audio objects (Atmos, DTS:X).
    static func carriesObjects(_ track: MediaDescription.Audio) -> Bool {
        track.spatialFormat.map { !$0.isEmpty && $0 != "None" } == true
            || track.profile?.contains("Atmos") == true || track.profile?.contains("DTS:X") == true
    }

    /// An E-AC-3 track with objects (JOC). The headset's own decoder renders it
    /// to a 12-channel (7.1.4) bed from its 5.1 core: measured on Quest 3.
    static func isJOC(_ track: MediaDescription.Audio) -> Bool {
        track.codec.lowercased() == "eac3" && carriesObjects(track)
    }

    /// Codecs that keep every sample, so encoding them lossy costs something.
    static func isLossless(_ track: MediaDescription.Audio) -> Bool {
        let codec = track.codec.lowercased()
        if ["flac", "alac", "truehd", "mlp"].contains(codec) || codec.hasPrefix("pcm") { return true }
        // DTS-HD Master Audio; the core and High Resolution are lossy.
        return codec == "dts" && track.profile?.uppercased().contains("MA") == true
    }

    /// Why this device can't decode a track as it is; nil when it can.
    static func audioProblem(_ track: MediaDescription.Audio, _ capabilities: DeviceCapabilities?) -> ConversionReason? {
        guard let capabilities else { return nil }
        let name = audioDecoderName(track)
        let decoders = capabilities.audio.filter { $0.codec == name }
        if decoders.isEmpty { return .audioCodec }
        // A JOC track's objects need only its 5.1 core decoded as input.
        let channels = isJOC(track) ? min(track.channels, 6) : track.channels
        return decoders.contains { $0.maxChannels >= channels } ? nil : .audioChannels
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
        if let index, let track = tracks.first(where: { $0.index == index }) { return track }
        if !language.isEmpty {
            let spoken = tracks.filter { $0.language.caseInsensitiveCompare(language) == .orderedSame }
            if let track = spoken.first(where: \.isDefault) ?? spoken.first { return track }
        }
        return tracks.first(where: \.isDefault) ?? tracks.first
    }

    static func decide(_ media: MediaDescription, capabilities: DeviceCapabilities?,
                       choice: PlaybackChoice) -> PlaybackDecision {
        let audio = selectAudio(media.audio, index: choice.audioIndex, language: choice.audioLanguage)
        let decision = decide(media, audio: audio, capabilities: capabilities, choice: choice)
        // Rather than encode the chosen track lossy, play an object track the
        // headset decodes as it is. A track the person picked is never swapped.
        guard let audio, audio.index != choice.audioIndex, !choice.forceAudioConversion, !isJOC(audio),
              decision.audioTarget?.codec == "aac",
              let objects = objectTrack(in: media.audio, instead: audio, capabilities: capabilities) else { return decision }
        var other = decide(media, audio: objects, capabilities: capabilities, choice: choice)
        guard other.audioTarget?.codec != "aac" else { return decision }
        other.substitutedAudio = audio.index
        return other
    }

    /// An E-AC-3 object track in the same language that needs no conversion.
    private static func objectTrack(in tracks: [MediaDescription.Audio], instead chosen: MediaDescription.Audio,
                                    capabilities: DeviceCapabilities?) -> MediaDescription.Audio? {
        let fitting = tracks.filter {
            isJOC($0) && !$0.isExternal && $0.language.caseInsensitiveCompare(chosen.language) == .orderedSame
                && audioProblem($0, capabilities) == nil
        }
        return fitting.first(where: \.isDefault) ?? fitting.first
    }

    private static func decide(_ media: MediaDescription, audio: MediaDescription.Audio?,
                               capabilities: DeviceCapabilities?, choice: PlaybackChoice) -> PlaybackDecision {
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

        var picture = video.map { videoProblems($0, capabilities) } ?? []
        let capped = choice.quality.caps(sourceBitrate: media.bitrate)
        if capped { picture.append(.bitrateCap) }
        if burn != nil { picture.append(.subtitleBurnIn) }
        if choice.forceVideoConversion { picture.append(.playbackFailed) }

        var sound: [ConversionReason] = []
        if let audio, let problem = audioProblem(audio, capabilities) { sound.append(problem) }
        if choice.forceAudioConversion, audio != nil { sound.append(.playbackFailed) }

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

        // What a cap leaves for the sound once the picture has what it needs.
        let allowance = capped ? choice.quality.maxBitrate.map { $0 - minimumVideoBitrate(choice.quality) } : nil
        var soundBitrate = 0
        if converting, let audio {
            let carried = segments == "ts" ? transportAudio : remuxableAudio
            let codec = audio.codec.lowercased()
            let copyable = carried.contains(codec)
            // A lossy track goes under a cap as it is: encoding it again only loses
            // more. A lossless one stays unless the cap has no room for it.
            let lossy = ["aac", "ac3", "eac3", "mp3", "opus"].contains(codec)
            let tooBig = !lossy && allowance.map { losslessBitrate(audio, channels: audio.channels) > $0 } == true
            if !sound.isEmpty || !copyable || tooBig {
                let target = audioTarget(audio, capabilities: capabilities, allowance: allowance, segments: segments)
                decision.audioTarget = target
                if target.codec == "flac" { soundBitrate = losslessBitrate(audio, channels: target.channels) }
                if sound.isEmpty, !capped { sound.append(.audioNotRemuxable) }
            } else if !lossy {
                soundBitrate = losslessBitrate(audio, channels: audio.channels)
            }
        }
        if !picture.isEmpty, let video {
            decision.videoTarget = videoTarget(video, media: media, capabilities: capabilities,
                                               quality: capped ? choice.quality : nil, soundBitrate: soundBitrate)
        }

        decision.method = !picture.isEmpty ? .videoTranscode : !sound.isEmpty ? .audioTranscode
            : converting ? .remux : .directPlay
        decision.reasons = (container + picture + sound).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        decision.notes = notes(media, decision, capabilities: capabilities)
        return decision
    }

    /// The picture a capped level must still carry for lossless sound to be
    /// worth its bits.
    static func minimumVideoBitrate(_ quality: LibraryStreamQuality) -> Int {
        switch quality {
        case .auto, .original: 0
        case .mbps40: 15_000_000
        case .mbps30: 10_000_000
        case .mbps20: 6_000_000
        case .mbps10: 4_000_000
        case .mbps4: 2_000_000
        case .mbps1_5: 800_000
        }
    }

    /// Bits a second a track takes sent without a lossy encoder, as it is or as FLAC.
    static func losslessBitrate(_ track: MediaDescription.Audio, channels: Int) -> Int {
        // A lossless source says what it takes itself; TrueHD and FLAC pack alike.
        if isLossless(track), !track.codec.lowercased().hasPrefix("pcm"), let own = track.bitrate, own > 0 {
            return own * channels / max(1, track.channels)
        }
        // FLAC of film sound is a little over half of plain PCM. A decoded
        // lossy track comes out as 24 bits too.
        return channels * (track.sampleRate ?? 48_000) * (track.bitDepth ?? 24) * 3 / 5
    }

    /// Lossless where the device can decode it and the link can carry it, so
    /// nothing is lost a second time; else AAC, which the notes own up to.
    private static func audioTarget(_ track: MediaDescription.Audio, capabilities: DeviceCapabilities?,
                                    allowance: Int?, segments: String) -> PlaybackDecision.AudioTarget {
        func channels(_ codec: String, default fallback: Int) -> Int {
            let decoder = capabilities?.audio.filter { $0.codec == codec }.map(\.maxChannels).max()
            return min(max(1, track.channels), decoder ?? fallback)
        }
        let lossless = capabilities == nil || capabilities?.audio.contains { $0.codec == "flac" } == true
        let count = channels("aac", default: 6)
        // Lossless unless that would mean losing channels AAC can keep, or
        // more bits than a cap has left.
        let flac = channels("flac", default: 8)
        if lossless, segments == "mp4", flac >= count,
           allowance.map({ losslessBitrate(track, channels: flac) <= $0 }) ?? true {
            return .init(codec: "flac", channels: flac, bitrate: nil)
        }
        return .init(codec: "aac", channels: count, bitrate: count > 6 ? 512_000 : count > 2 ? 384_000 : 256_000)
    }

    private static func videoTarget(_ video: MediaDescription.Video, media: MediaDescription,
                                    capabilities: DeviceCapabilities?, quality: LibraryStreamQuality?,
                                    soundBitrate: Int) -> PlaybackDecision.VideoTarget {
        // An HDR picture is asked for as HEVC, which can carry ten bits.
        let keepsDepth = isHDR(video.rangeType)
            && capabilities?.video.contains { $0.codec == "hevc" && $0.maxBitDepth >= 10 } != false
        let codec = keepsDepth ? "hevc" : "h264"
        let decoder = capabilities?.video.filter { $0.codec == codec }
        var width = video.width > 0 ? video.width : 3840
        var height = video.height > 0 ? video.height : 2160
        width = min(width, decoder?.map(\.maxWidth).max() ?? width)
        height = min(height, decoder?.map(\.maxHeight).max() ?? height)
        if let quality, var maxWidth = quality.maxWidth, var maxHeight = quality.maxHeight, let cap = quality.maxBitrate {
            let bitrate = max(500_000, cap - max(640_000, soundBitrate))
            // With lossless sound beside it the picture can be left under about
            // 7 Mbps, where Jellyfin sends H.264 at 720p whatever is asked. Ask
            // for that, so the plan says what will arrive.
            if codec == "h264", bitrate < 7_000_000 {
                maxWidth = min(maxWidth, 1280)
                maxHeight = min(maxHeight, 720)
            }
            return .init(codec: codec, maxWidth: min(width, maxWidth), maxHeight: min(height, maxHeight),
                         bitrate: bitrate)
        }
        // No cap was asked for: enough bits to stand in for the source.
        let source = video.bitrate ?? media.bitrate ?? 0
        let efficient = ["hevc", "av1", "vp9"].contains(videoCodecName(video.codec))
        let pixels = width * height
        let floor = pixels > 2560 * 1440 ? 40_000_000 : pixels > 1920 * 1080 ? 24_000_000
            : pixels > 1280 * 720 ? 12_000_000 : pixels > 854 * 480 ? 6_000_000 : 3_000_000
        let scaled = Int(Double(source) * (efficient ? 1.7 : 1.2))
        return .init(codec: codec, maxWidth: width, maxHeight: height, bitrate: min(80_000_000, max(floor, scaled)))
    }

    static func isHDR(_ rangeType: String) -> Bool {
        !["", "SDR", "Unknown"].contains(rangeType)
    }

    private static func notes(_ media: MediaDescription, _ decision: PlaybackDecision,
                              capabilities: DeviceCapabilities?) -> [PlaybackNote] {
        var notes: [PlaybackNote] = []
        if let audio = decision.audio {
            if carriesObjects(audio) { notes.append(.objectAudioNotRendered) }
            if let target = decision.audioTarget {
                if target.codec == "aac" { notes.append(.audioLossy) }
                // The server converts a JOC track's 5.1 core alone, so the
                // headset's 12-channel rendering of it is lost.
                if target.channels < (isJOC(audio) ? 12 : audio.channels) { notes.append(.audioDownmixed) }
            }
        }
        if let video = media.video {
            let range = video.rangeType
            let hdr = isHDR(range)
            if let target = decision.videoTarget {
                if hdr { notes.append(.hdrConvertedToSDR) }
                if target.maxWidth < video.width || target.maxHeight < video.height { notes.append(.videoDownscaled) }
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

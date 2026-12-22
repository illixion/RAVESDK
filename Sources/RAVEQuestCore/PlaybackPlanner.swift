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
        /// Frames a second, where the server says.
        var frameRate = 0.0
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
    private static let remuxableAudio: Set<String> = ["aac", "ac3", "eac3", "mp3", "flac", "opus", "alac"]
    private static let transportAudio: Set<String> = ["aac", "ac3", "eac3", "mp3"]

    /// What the sound may cost on a poor link (5.1: E-AC-3 with objects is
    /// 768k, AAC 385k measured) and on a very poor one (AAC stereo, 193k).
    static let surroundCeiling = 800_000
    static let stereoCeiling = 256_000

    /// How a track's sound is to be sent.
    private enum SoundForm: Equatable {
        /// As it is, or converted losing as little as possible.
        case faithful
        case compressed
        case surround
        /// No more than this many bits a second.
        case ceiling(Int)
    }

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
        let chosen = selectAudio(media.audio, index: choice.audioIndex, language: choice.audioLanguage)
        // A track the person picked is never swapped for another.
        let picked = choice.audioIndex != nil && chosen?.index == choice.audioIndex
        let preference = choice.audioPreference
        var track = chosen
        var reason: LibraryAudioPreferenceReason?
        if let chosen {
            (track, reason) = preferred(preference, chosen: chosen, picked: picked, in: media.audio,
                                        capabilities: capabilities)
        }
        let form: SoundForm = switch preference {
        case .compressed: .compressed
        case .surround where reason == nil: .surround
        default: .faithful
        }
        var decision = decide(media, audio: track, form: form, capabilities: capabilities, choice: choice)

        // Rather than encode a preselected track lossy, play an object track
        // the headset decodes as it is.
        if !picked, form == .faithful, !choice.forceAudioConversion, let current = track, !isJOC(current),
           decision.audioTarget?.codec == "aac",
           let objects = objectTrack(in: media.audio, instead: current, capabilities: capabilities) {
            let other = decide(media, audio: objects, form: .faithful, capabilities: capabilities, choice: choice)
            if other.audioTarget?.codec != "aac" { decision = other }
        }

        // A link that can't carry the whole stream costs sound before the
        // picture loses anything more.
        if let current = decision.audio, let bitrate = decision.audioBitrate,
           let ceiling = audioCeiling(choice, sound: bitrate,
                                      video: videoBitrate(decision, media: media, sound: bitrate)),
           bitrate > ceiling {
            // A lighter track already in the file beats encoding one. Only the
            // server can leave the heavier one out, so the file isn't sent as it is.
            var reduced: PlaybackDecision?
            if !picked, ceiling >= surroundCeiling,
               let lighter = lighterTrack(in: media.audio, instead: current, under: ceiling,
                                          capabilities: capabilities) {
                reduced = decide(media, audio: lighter, form: .faithful, viaServer: true,
                                 capabilities: capabilities, choice: choice)
            }
            decision = reduced ?? decide(media, audio: current, form: .ceiling(ceiling), viaServer: true,
                                         capabilities: capabilities, choice: choice)
            decision.notes.append(.audioNetwork)
            if reason == nil, !meets(preference, decision) { reason = .network }
        }

        if let original = chosen, let audio = decision.audio, audio.index != original.index {
            decision.substitutedAudio = original.index
            // Another track can lose as much as a conversion does; say so too.
            if isLossless(original), !isLossless(audio) { add(.audioLossy, to: &decision) }
            if !isJOC(audio), audio.channels < original.channels { add(.audioDownmixed, to: &decision) }
        }
        if let reason {
            decision.preferenceReason = reason
            add(.audioFormatUnavailable, to: &decision)
        }
        return decision
    }

    private static func add(_ note: PlaybackNote, to decision: inout PlaybackDecision) {
        if !decision.notes.contains(note) { decision.notes.append(note) }
    }

    /// The track that meets the preference, or the chosen one and why none does.
    private static func preferred(
        _ preference: LibraryAudioPreference, chosen: MediaDescription.Audio, picked: Bool,
        in tracks: [MediaDescription.Audio], capabilities: DeviceCapabilities?
    ) -> (MediaDescription.Audio, LibraryAudioPreferenceReason?) {
        let others = picked ? [] : tracks.filter { $0.index != chosen.index && stands($0, for: chosen) }
        let candidates = [chosen] + others
        func playsAsIs(_ track: MediaDescription.Audio) -> Bool {
            !track.isExternal && audioProblem(track, capabilities) == nil
        }
        switch preference {
        case .automatic:
            return (chosen, nil)
        case .objectAudio:
            // Nothing here renders objects. An E-AC-3 object track the headset
            // decodes to channels is not the same thing, so it isn't offered as one.
            let objects = (picked ? [chosen] : tracks).contains(where: carriesObjects)
            return (chosen, objects ? .noObjectRenderer : .noObjects)
        case .lossless:
            func keeps(_ track: MediaDescription.Audio) -> Bool {
                guard isLossless(track) else { return false }
                return playsAsIs(track) && remuxableAudio.contains(track.codec.lowercased())
                    || capabilities?.audio.contains { $0.codec == "flac" } != false
            }
            if let track = candidates.first(where: keeps) { return (track, nil) }
            if candidates.contains(where: isLossless) { return (chosen, .noDecoder) }
            let another = tracks.contains { $0.index != chosen.index && stands($0, for: chosen) && isLossless($0) }
            return (chosen, picked && another ? .trackPicked : .sourceLossy)
        case .compressed:
            // A lossy track the file already has beats encoding one.
            let lossy = candidates.filter { !isLossless($0) && playsAsIs($0) }
            return (lossy.min(by: isBetterLossy) ?? chosen, nil)
        case .surround:
            let plain = candidates.filter { $0.channels == 6 && !carriesObjects($0) && playsAsIs($0) }
            if let track = plain.first(where: \.isDefault) ?? plain.first { return (track, nil) }
            return (chosen, chosen.channels >= 6 ? nil : .sourceStereo)
        }
    }

    /// Whether `other` can play instead of `track`: the same language, the
    /// same film sound (not a commentary), and no fewer of its channels.
    private static func stands(_ other: MediaDescription.Audio, for track: MediaDescription.Audio) -> Bool {
        !other.isExternal && other.language.caseInsensitiveCompare(track.language) == .orderedSame
            && !other.name.lowercased().contains("comment") && other.channels >= min(track.channels, 6)
    }

    /// Objects the headset keeps, then channels, then the file's own default.
    private static func isBetterLossy(_ a: MediaDescription.Audio, _ b: MediaDescription.Audio) -> Bool {
        (isJOC(a) ? 1 : 0, a.channels, a.isDefault ? 1 : 0) > (isJOC(b) ? 1 : 0, b.channels, b.isDefault ? 1 : 0)
    }

    private static func meets(_ preference: LibraryAudioPreference, _ decision: PlaybackDecision) -> Bool {
        guard let audio = decision.audio else { return true }
        switch preference {
        case .automatic, .objectAudio, .compressed: return true
        case .lossless: return isLossless(audio) && decision.audioTarget?.codec != "aac"
        case .surround: return (decision.audioTarget?.channels ?? audio.channels) >= 6
        }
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

    /// A lossy track of the same sound that fits under `ceiling` untouched.
    private static func lighterTrack(in tracks: [MediaDescription.Audio], instead current: MediaDescription.Audio,
                                     under ceiling: Int, capabilities: DeviceCapabilities?) -> MediaDescription.Audio? {
        guard current.channels > 2 else { return nil }
        return tracks.filter {
            $0.index != current.index && stands($0, for: current) && !isLossless($0)
                && audioProblem($0, capabilities) == nil && trackBitrate($0) <= ceiling
                && remuxableAudio.contains($0.codec.lowercased())
        }.min(by: isBetterLossy)
    }

    /// The most the sound may cost, bits a second, or nil for no limit. The
    /// level's number is the video's alone, so only a poor link costs sound:
    /// the measured throughput, or the two lowest levels before anything is
    /// measured. A lossless or surround choice holds while the link carries it.
    static func audioCeiling(_ choice: PlaybackChoice, sound: Int, video: Int) -> Int? {
        let poorLevel = choice.quality == .mbps4 || choice.quality == .mbps1_5
        let holds = choice.audioPreference == .lossless || choice.audioPreference == .surround
        guard let link = choice.linkBitrate, link > 0 else {
            guard !holds, poorLevel else { return nil }
            return choice.quality == .mbps4 ? surroundCeiling : stereoCeiling
        }
        let usable = link / 5 * 4
        if video + sound <= usable { return nil }
        // A link that is merely too slow for this level steps the picture's bitrate, not the sound.
        if !holds, !poorLevel, link >= 5_000_000 { return nil }
        let room = usable - video
        if room >= surroundCeiling { return surroundCeiling }
        // Where not even stereo would make the stream fit, a chosen format is left to the video to give way for.
        return holds && !poorLevel && room < stereoCeiling ? nil : stereoCeiling
    }

    /// The video's share of the stream, bits a second.
    private static func videoBitrate(_ decision: PlaybackDecision, media: MediaDescription, sound: Int) -> Int {
        decision.videoTarget?.bitrate ?? media.video?.bitrate ?? max(0, (media.bitrate ?? 0) - sound)
    }

    /// What a track costs sent as it is.
    static func trackBitrate(_ track: MediaDescription.Audio) -> Int {
        if let own = track.bitrate, own > 0 { return own }
        return isLossless(track) ? losslessBitrate(track, channels: track.channels) : track.channels * 128_000
    }

    /// Whether the form needs the track converted.
    private static func rejects(_ form: SoundForm, _ track: MediaDescription.Audio) -> Bool {
        switch form {
        case .faithful: false
        case .compressed: isLossless(track)
        // Objects make an E-AC-3 track more than 5.1 once the headset decodes it.
        case .surround: track.channels > 6 || carriesObjects(track)
        case .ceiling(let most): trackBitrate(track) > most
        }
    }

    private static func decide(_ media: MediaDescription, audio: MediaDescription.Audio?, form: SoundForm,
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
        if let audio, rejects(form, audio) {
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
            let carried = segments == "ts" ? transportAudio : remuxableAudio
            if !sound.isEmpty || !carried.contains(audio.codec.lowercased()) {
                decision.audioTarget = audioTarget(audio, form: form, capabilities: capabilities, segments: segments)
                if sound.isEmpty { sound.append(.audioNotRemuxable) }
            }
        }
        decision.audioBitrate = audio.map { track in
            guard let target = decision.audioTarget else { return trackBitrate(track) }
            return target.bitrate ?? losslessBitrate(track, channels: target.channels)
        }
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

    /// Bits a second a track takes sent without a lossy encoder, as it is or as FLAC.
    static func losslessBitrate(_ track: MediaDescription.Audio, channels: Int) -> Int {
        // A lossless source says what it takes itself; TrueHD and FLAC pack alike.
        if isLossless(track), !track.codec.lowercased().hasPrefix("pcm"), let own = track.bitrate, own > 0 {
            return own * channels / max(1, track.channels)
        }
        // FLAC of film sound is a little over half of plain PCM, and a decoded
        // lossy track has about sixteen bits to keep (2.6 Mbps of 5.1, measured).
        let depth = isLossless(track) ? track.bitDepth ?? 24 : 16
        return channels * (track.sampleRate ?? 48_000) * depth * 3 / 5
    }

    /// As little loss as the form allows: lossless where the device can decode
    /// it, else AAC, which the notes own up to.
    private static func audioTarget(_ track: MediaDescription.Audio, form: SoundForm,
                                    capabilities: DeviceCapabilities?, segments: String) -> PlaybackDecision.AudioTarget {
        func channels(_ codec: String, default fallback: Int) -> Int {
            let decoder = capabilities?.audio.filter { $0.codec == codec }.map(\.maxChannels).max()
            return min(max(1, track.channels), decoder ?? fallback)
        }
        func aac(_ count: Int, stereo: Int = 256_000) -> PlaybackDecision.AudioTarget {
            .init(codec: "aac", channels: count, bitrate: count > 6 ? 512_000 : count > 2 ? 384_000 : stereo)
        }
        let flacWorks = segments == "mp4"
            && (capabilities == nil || capabilities?.audio.contains { $0.codec == "flac" } == true)
        // Jellyfin's AAC encoder (libfdk_aac) stops at 5.1, whatever is asked.
        let count = min(channels("aac", default: 6), 6), flac = channels("flac", default: 8)
        switch form {
        case .compressed:
            return aac(count)
        case .ceiling(let most):
            return aac(min(count, most >= surroundCeiling ? 6 : 2), stereo: 192_000)
        case .surround:
            return flacWorks ? .init(codec: "flac", channels: min(flac, 6), bitrate: nil) : aac(min(count, 6))
        case .faithful:
            // Lossless unless that would mean losing channels AAC can keep.
            return flacWorks && flac >= count ? .init(codec: "flac", channels: flac, bitrate: nil) : aac(count)
        }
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
        if let cap = quality?.maxBitrate {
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
            (target.width, target.height) = expectedSize(width, height, bitrate: bitrate, codec: codec,
                                                         frameRate: video.frameRate)
            if codec == "hevc" {
                let fallback = expectedSize(width, height, bitrate: bitrate, codec: "h264", frameRate: video.frameRate)
                if fallback.0 < target.width { (target.h264Width, target.h264Height) = (fallback.0, fallback.1) }
            }
        }
        return target
    }

    private static func expectedSize(_ width: Int, _ height: Int, bitrate: Int, codec: String,
                                     frameRate: Double) -> (Int, Int) {
        guard let limit = serverWidthLimit(bitrate: bitrate, codec: codec, frameRate: frameRate),
              limit < width else { return (width, height) }
        return (limit, height * limit / width / 2 * 2)
    }

    /// The widest picture Jellyfin encodes below a source's bitrate, or nil for
    /// no limit (`ResolutionNormalizer` and `ScaleBitrate` of 12.2; measured on
    /// the dev server: 6 Mbps H.264 came as 1280x720, 7.5 Mbps as 1920x1080).
    /// No request gets past it: the server takes any asked size as a ceiling.
    static func serverWidthLimit(bitrate: Int, codec: String, frameRate: Double) -> Int? {
        var factor = codec == "hevc" ? 1 / 0.6 : 1
        switch bitrate {
        case ...500_000: factor = max(factor, 4)
        case ...1_000_000: factor = max(factor, 3)
        case ...2_000_000: factor = max(factor, 2.5)
        case ...3_000_000: factor = max(factor, 2)
        case 30_000_000...: factor = 1
        default: break
        }
        let rate = frameRate > 0 ? frameRate : 30
        let scale = rate <= 30 ? 30 / rate : 1 / (rate / 30).squareRoot()
        let reference = (Double(bitrate) * factor).rounded() * scale
        let widths: [(Double, Int)] = [(365_000, 416), (730_000, 640), (1_100_000, 768), (3_000_000, 960),
                                       (6_000_000, 1280), (13_500_000, 1920), (28_000_000, 2560), (50_000_000, 3840)]
        return widths.first { reference <= $0.0 }?.1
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

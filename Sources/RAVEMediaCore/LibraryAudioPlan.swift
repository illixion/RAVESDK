/*
 Which of a title's sounds plays, and in what form: the rules every Library
 player shares (the Apple apps and the Quest app).

 A quality level is the picture's bitrate alone. The sound is a separate choice
 (`LibraryAudioPreference`): by default the title's own track, untouched or
 converted without loss. It is made smaller, to 5.1 and then stereo, only where
 the connection can't carry it, and the player says so. Nothing here is a
 decoder or a player: a platform says what it decodes (`LibraryAudioDecoder`)
 and turns the plan into its stream request.
 */

/// One audio track of a title, as far as choosing what plays depends on it.
public struct LibraryAudioStream: Codable, Sendable, Equatable {
    /// The stream's index in the file, as the server numbers it.
    public var index: Int
    public var codec: String
    public var profile: String?
    public var channels: Int
    public var language: String
    public var name: String
    public var isDefault: Bool
    public var isExternal: Bool
    /// "DolbyAtmos" or "DTSX" when the track carries objects.
    public var spatialFormat: String?
    /// Bits a second, sample rate and bits a sample, where the server says.
    public var bitrate: Int?
    public var sampleRate: Int?
    public var bitDepth: Int?

    public init(index: Int, codec: String, profile: String? = nil, channels: Int = 2, language: String = "",
                name: String = "", isDefault: Bool = false, isExternal: Bool = false, spatialFormat: String? = nil,
                bitrate: Int? = nil, sampleRate: Int? = nil, bitDepth: Int? = nil) {
        self.index = index
        self.codec = codec
        self.profile = profile
        self.channels = channels
        self.language = language
        self.name = name
        self.isDefault = isDefault
        self.isExternal = isExternal
        self.spatialFormat = spatialFormat
        self.bitrate = bitrate
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
    }

    /// The decoder the track needs: Jellyfin's codec name, with "dtshd" for the
    /// DTS-HD extensions and "pcm" for plain PCM.
    public var decoderName: String {
        let codec = codec.lowercased()
        if codec == "dts", profile?.uppercased().contains("HD") == true { return "dtshd" }
        if ["pcm_s16le", "pcm_s16be", "pcm_s24le", "pcm_s32le", "pcm_f32le", "pcm_u8"].contains(codec) { return "pcm" }
        return codec
    }

    /// Whether the track carries audio objects (Atmos, DTS:X).
    public var carriesObjects: Bool {
        spatialFormat.map { !$0.isEmpty && $0 != "None" } == true
            || profile?.contains("Atmos") == true || profile?.contains("DTS:X") == true
    }

    /// An E-AC-3 track with objects (JOC): a channel decoder plays its 5.1
    /// core, or renders the objects to a fixed bed of its own.
    public var isJOC: Bool { codec.lowercased() == "eac3" && carriesObjects }

    /// Codecs that keep every sample, so encoding them lossy costs something.
    public var isLossless: Bool {
        let codec = codec.lowercased()
        if ["flac", "alac", "truehd", "mlp"].contains(codec) || codec.hasPrefix("pcm") { return true }
        // DTS-HD Master Audio; the core and High Resolution are lossy.
        return codec == "dts" && profile?.uppercased().contains("MA") == true
    }

    /// What the track costs sent as it is, bits a second.
    public var sentBitrate: Int {
        if let bitrate, bitrate > 0 { return bitrate }
        return isLossless ? LibraryAudioPlanner.losslessBitrate(self, channels: channels) : channels * 128_000
    }
}

/// What a player decodes of sound: a codec (`LibraryAudioStream.decoderName`)
/// and the most channels of it.
public struct LibraryAudioDecoder: Codable, Sendable, Equatable {
    public var codec: String
    public var maxChannels: Int

    public init(codec: String, maxChannels: Int) {
        self.codec = codec
        self.maxChannels = maxChannels
    }
}

/// What a converted track is sent as. A nil bitrate is lossless.
public struct LibraryAudioTarget: Sendable, Equatable {
    public var codec: String
    public var channels: Int
    public var bitrate: Int?

    public init(codec: String, channels: Int, bitrate: Int?) {
        self.codec = codec
        self.channels = channels
        self.bitrate = bitrate
    }
}

/// How a track's sound is to be sent.
public enum LibrarySoundForm: Sendable, Equatable {
    /// As it is, or converted losing as little as possible.
    case faithful
    /// Lossy.
    case compressed
    /// A plain 5.1 mix.
    case surround
    /// No more than this many bits a second.
    case ceiling(Int)
}

/// Why a player can't take a track as it is.
public enum LibraryAudioProblem: Sendable, Equatable { case codec, channels }

/// Whether audio objects can be rendered as objects here.
public enum LibraryObjectSupport: Sendable, Equatable {
    /// Nothing renders them.
    case unrendered
    /// The server sends objects the player renders: whether it has this title's.
    case server(hasObjects: Bool)
}

/// The track that plays and the form it takes.
public struct LibraryAudioPlan: Sendable, Equatable {
    public var stream: LibraryAudioStream
    public var form: LibrarySoundForm
    /// Only the server can do this: the file can't be played as it is.
    public var needsServer: Bool
    /// What the server converts the track to; nil when it goes as it is.
    public var target: LibraryAudioTarget?
    /// What the sound costs as sent, bits a second.
    public var bitrate: Int
    /// Why the preference isn't what plays.
    public var reason: LibraryAudioPreferenceReason?
    /// The sound is smaller than asked because the connection can't carry it.
    public var isReducedForNetwork: Bool
    /// The track that would have played, when another does.
    public var replaced: LibraryAudioStream?
}

public enum LibraryAudioPlanner {
    /// What the sound may cost on a poor link (5.1: E-AC-3 with objects is
    /// 768k, AAC 385k measured) and on a very poor one (AAC stereo, 193k).
    public static let surroundCeiling = 800_000
    public static let stereoCeiling = 256_000

    /// What a server can put into HLS segments without re-encoding, and Apple
    /// and Android players read back.
    public static let fragmentedMP4Codecs: Set<String> = ["aac", "ac3", "eac3", "mp3", "flac", "opus", "alac"]
    public static let transportStreamCodecs: Set<String> = ["aac", "ac3", "eac3", "mp3"]

    /// Why `decoders` can't take a track as it is; nil when they can, or
    /// nothing is known of them.
    public static func problem(_ track: LibraryAudioStream, decoders: [LibraryAudioDecoder]?) -> LibraryAudioProblem? {
        guard let decoders else { return nil }
        let fitting = decoders.filter { $0.codec == track.decoderName }
        if fitting.isEmpty { return .codec }
        // A JOC track's objects need only its 5.1 core decoded as input.
        let channels = track.isJOC ? min(track.channels, 6) : track.channels
        return fitting.contains { $0.maxChannels >= channels } ? nil : .channels
    }

    /// The asked-for track, else the preferred language, else the file's default.
    public static func select(_ tracks: [LibraryAudioStream], index: Int?, language: String = "") -> LibraryAudioStream? {
        if let index, let track = tracks.first(where: { $0.index == index }) { return track }
        if !language.isEmpty {
            let spoken = tracks.filter { $0.language.caseInsensitiveCompare(language) == .orderedSame }
            if let track = spoken.first(where: \.isDefault) ?? spoken.first { return track }
        }
        return tracks.first(where: \.isDefault) ?? tracks.first
    }

    /// The plan for a title's sound, or nil when it has none.
    ///
    /// `send` says what a player would be sent for a track in a form (the
    /// conversion, or nil for the track as it is) and what the picture costs
    /// beside it, bits a second; `viaServer` when only the server can do it.
    public static func plan(
        _ tracks: [LibraryAudioStream], preference: LibraryAudioPreference, index: Int?, language: String = "",
        quality: LibraryStreamQuality, linkBitrate: Int?, decoders: [LibraryAudioDecoder]?,
        objects: LibraryObjectSupport = .unrendered, forcedConversion: Bool = false,
        send: (LibraryAudioStream, LibrarySoundForm, _ viaServer: Bool) -> (target: LibraryAudioTarget?, videoBitrate: Int)
    ) -> LibraryAudioPlan? {
        guard let chosen = select(tracks, index: index, language: language) else { return nil }
        // A track the person picked is never swapped for another.
        let picked = index != nil && chosen.index == index
        var (track, reason) = preferred(preference, chosen: chosen, picked: picked, in: tracks,
                                        decoders: decoders, objects: objects)
        var form: LibrarySoundForm = switch preference {
        case .compressed: .compressed
        case .surround where reason == nil: .surround
        default: .faithful
        }
        var needsServer = false
        var reduced = false
        var sent = send(track, form, false)

        // Rather than encode a preselected track lossy, play an object track
        // the player decodes as it is.
        if !picked, form == .faithful, !forcedConversion, !track.isJOC, sent.target?.codec == "aac",
           let joc = objectTrack(in: tracks, instead: track, decoders: decoders) {
            let other = send(joc, .faithful, false)
            if other.target?.codec != "aac" { (track, sent) = (joc, other) }
        }

        // A link that can't carry the whole stream costs sound before the
        // picture loses anything more.
        let bitrate = sentBitrate(track, target: sent.target)
        if let ceiling = ceiling(quality: quality, preference: preference, linkBitrate: linkBitrate,
                                 sound: bitrate, video: sent.videoBitrate), bitrate > ceiling {
            // A lighter track already in the file beats encoding one. Only the
            // server can leave the heavier one out, so the file isn't sent as it is.
            if !picked, ceiling >= surroundCeiling,
               let lighter = lighterTrack(in: tracks, instead: track, under: ceiling, decoders: decoders) {
                (track, form) = (lighter, .faithful)
            } else {
                form = .ceiling(ceiling)
            }
            needsServer = true
            reduced = true
            sent = send(track, form, true)
            if reason == nil, !meets(preference, track, target: sent.target) { reason = .network }
        }

        return LibraryAudioPlan(stream: track, form: form, needsServer: needsServer, target: sent.target,
                                bitrate: sentBitrate(track, target: sent.target), reason: reason,
                                isReducedForNetwork: reduced,
                                replaced: track.index == chosen.index ? nil : chosen)
    }

    /// The most the sound may cost, bits a second, or nil for no limit. The
    /// level's number is the video's alone, so only a poor link costs sound:
    /// the measured throughput, or the two lowest levels before anything is
    /// measured. A lossless or surround choice holds while the link carries it.
    public static func ceiling(quality: LibraryStreamQuality, preference: LibraryAudioPreference,
                               linkBitrate: Int?, sound: Int, video: Int) -> Int? {
        let poorLevel = quality == .mbps4 || quality == .mbps1_5
        let holds = preference == .lossless || preference == .surround
        guard let link = linkBitrate, link > 0 else {
            guard !holds, poorLevel else { return nil }
            return quality == .mbps4 ? surroundCeiling : stereoCeiling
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

    /// Whether the form needs the track converted.
    public static func rejects(_ form: LibrarySoundForm, _ track: LibraryAudioStream) -> Bool {
        switch form {
        case .faithful: false
        case .compressed: track.isLossless
        // Objects make an E-AC-3 track more than 5.1 once a player decodes it.
        case .surround: track.channels > 6 || track.carriesObjects
        case .ceiling(let most): track.sentBitrate > most
        }
    }

    /// What a server stream sends for `track`: nil to copy it, else what it is
    /// converted to. `forced` converts whatever the form allows.
    public static func serverTarget(_ track: LibraryAudioStream, form: LibrarySoundForm,
                                    decoders: [LibraryAudioDecoder]?, transportStream: Bool = false,
                                    forced: Bool = false) -> LibraryAudioTarget? {
        let carried = transportStream ? transportStreamCodecs : fragmentedMP4Codecs
        guard forced || problem(track, decoders: decoders) != nil || rejects(form, track)
            || !carried.contains(track.codec.lowercased()) else { return nil }
        return convertedTarget(track, form: form, decoders: decoders, transportStream: transportStream)
    }

    /// As little loss as the form allows: lossless where the player can decode
    /// it, else AAC.
    public static func convertedTarget(_ track: LibraryAudioStream, form: LibrarySoundForm,
                                       decoders: [LibraryAudioDecoder]?, transportStream: Bool = false) -> LibraryAudioTarget {
        func channels(_ codec: String, default fallback: Int) -> Int {
            let most = decoders?.filter { $0.codec == codec }.map(\.maxChannels).max()
            return min(max(1, track.channels), most ?? fallback)
        }
        func aac(_ count: Int, stereo: Int = 256_000) -> LibraryAudioTarget {
            LibraryAudioTarget(codec: "aac", channels: count,
                               bitrate: count > 6 ? 512_000 : count > 2 ? 384_000 : stereo)
        }
        let flacWorks = !transportStream && (decoders == nil || decoders?.contains { $0.codec == "flac" } == true)
        // Jellyfin's AAC encoder (libfdk_aac) stops at 5.1, whatever is asked.
        let count = min(channels("aac", default: 6), 6), flac = channels("flac", default: 8)
        switch form {
        case .compressed:
            return aac(count)
        case .ceiling(let most):
            return aac(min(count, most >= surroundCeiling ? 6 : 2), stereo: 192_000)
        case .surround:
            return flacWorks ? LibraryAudioTarget(codec: "flac", channels: min(flac, 6), bitrate: nil) : aac(min(count, 6))
        case .faithful:
            // Lossless unless that would mean losing channels AAC can keep.
            return flacWorks && flac >= count ? LibraryAudioTarget(codec: "flac", channels: flac, bitrate: nil) : aac(count)
        }
    }

    /// What a track costs sent as `target` (nil: as it is).
    public static func sentBitrate(_ track: LibraryAudioStream, target: LibraryAudioTarget?) -> Int {
        guard let target else { return track.sentBitrate }
        return target.bitrate ?? losslessBitrate(track, channels: target.channels)
    }

    /// Bits a second a track takes sent without a lossy encoder, as it is or as FLAC.
    public static func losslessBitrate(_ track: LibraryAudioStream, channels: Int) -> Int {
        // A lossless source says what it takes itself; TrueHD and FLAC pack alike.
        if track.isLossless, !track.codec.lowercased().hasPrefix("pcm"), let own = track.bitrate, own > 0 {
            return own * channels / max(1, track.channels)
        }
        // FLAC of film sound is a little over half of plain PCM, and a decoded
        // lossy track has about sixteen bits to keep (2.6 Mbps of 5.1, measured).
        let depth = track.isLossless ? track.bitDepth ?? 24 : 16
        return channels * (track.sampleRate ?? 48_000) * depth * 3 / 5
    }

    /// The track that meets the preference, or the chosen one and why none does.
    static func preferred(
        _ preference: LibraryAudioPreference, chosen: LibraryAudioStream, picked: Bool,
        in tracks: [LibraryAudioStream], decoders: [LibraryAudioDecoder]?, objects: LibraryObjectSupport
    ) -> (LibraryAudioStream, LibraryAudioPreferenceReason?) {
        let others = picked ? [] : tracks.filter { $0.index != chosen.index && stands($0, for: chosen) }
        let candidates = [chosen] + others
        func playsAsIs(_ track: LibraryAudioStream) -> Bool {
            !track.isExternal && problem(track, decoders: decoders) == nil
        }
        switch preference {
        case .automatic:
            return (chosen, nil)
        case .objectAudio:
            // An E-AC-3 object track a player decodes to channels is not the same
            // thing, so it isn't offered as one.
            let carried = (picked ? [chosen] : tracks).contains(where: \.carriesObjects)
            return switch objects {
            case .server(hasObjects: true): (chosen, nil)
            case .server: (chosen, carried ? .noObjectServer : .noObjects)
            case .unrendered: (chosen, carried ? .noObjectRenderer : .noObjects)
            }
        case .lossless:
            func keeps(_ track: LibraryAudioStream) -> Bool {
                guard track.isLossless else { return false }
                return playsAsIs(track) && fragmentedMP4Codecs.contains(track.codec.lowercased())
                    || decoders?.contains { $0.codec == "flac" } != false
            }
            if let track = candidates.first(where: keeps) { return (track, nil) }
            if candidates.contains(where: \.isLossless) { return (chosen, .noDecoder) }
            let another = tracks.contains { $0.index != chosen.index && stands($0, for: chosen) && $0.isLossless }
            return (chosen, picked && another ? .trackPicked : .sourceLossy)
        case .compressed:
            // A lossy track the file already has beats encoding one.
            let lossy = candidates.filter { !$0.isLossless && playsAsIs($0) }
            return (lossy.min(by: isBetterLossy) ?? chosen, nil)
        case .surround:
            let plain = candidates.filter { $0.channels == 6 && !$0.carriesObjects && playsAsIs($0) }
            if let track = plain.first(where: \.isDefault) ?? plain.first { return (track, nil) }
            return (chosen, chosen.channels >= 6 ? nil : .sourceStereo)
        }
    }

    /// Whether `other` can play instead of `track`: the same language, the
    /// same film sound (not a commentary), and no fewer of its channels.
    static func stands(_ other: LibraryAudioStream, for track: LibraryAudioStream) -> Bool {
        !other.isExternal && other.language.caseInsensitiveCompare(track.language) == .orderedSame
            && !other.name.lowercased().contains("comment") && other.channels >= min(track.channels, 6)
    }

    /// Objects the player keeps, then channels, then the file's own default.
    static func isBetterLossy(_ a: LibraryAudioStream, _ b: LibraryAudioStream) -> Bool {
        (a.isJOC ? 1 : 0, a.channels, a.isDefault ? 1 : 0) > (b.isJOC ? 1 : 0, b.channels, b.isDefault ? 1 : 0)
    }

    static func meets(_ preference: LibraryAudioPreference, _ track: LibraryAudioStream,
                      target: LibraryAudioTarget?) -> Bool {
        switch preference {
        case .automatic, .objectAudio, .compressed: true
        case .lossless: track.isLossless && target?.codec != "aac"
        case .surround: (target?.channels ?? track.channels) >= 6
        }
    }

    /// An E-AC-3 object track in the same language that needs no conversion.
    static func objectTrack(in tracks: [LibraryAudioStream], instead chosen: LibraryAudioStream,
                            decoders: [LibraryAudioDecoder]?) -> LibraryAudioStream? {
        let fitting = tracks.filter {
            $0.isJOC && !$0.isExternal && $0.language.caseInsensitiveCompare(chosen.language) == .orderedSame
                && problem($0, decoders: decoders) == nil
        }
        return fitting.first(where: \.isDefault) ?? fitting.first
    }

    /// A lossy track of the same sound that fits under `ceiling` untouched.
    static func lighterTrack(in tracks: [LibraryAudioStream], instead current: LibraryAudioStream, under ceiling: Int,
                             decoders: [LibraryAudioDecoder]?) -> LibraryAudioStream? {
        guard current.channels > 2 else { return nil }
        return tracks.filter {
            $0.index != current.index && stands($0, for: current) && !$0.isLossless
                && problem($0, decoders: decoders) == nil && $0.sentBitrate <= ceiling
                && fragmentedMP4Codecs.contains($0.codec.lowercased())
        }.min(by: isBetterLossy)
    }
}

extension LibraryStreamQuality {
    /// Where a stream that keeps stalling goes: the next level down that the
    /// measured link carries with its sound, passing over ones it can't. At the
    /// bottom, the same level again when only the sound is left to give way;
    /// nil when there is nothing lower to try.
    public static func stepDown(from current: LibraryStreamQuality?, sourceBitrate: Int?,
                                linkBitrate: Int?, soundBitrate: Int?) -> LibraryStreamQuality? {
        let next = stepDown(from: current, sourceBitrate: sourceBitrate)
        guard let link = linkBitrate, link > 0, let sound = soundBitrate else { return next }
        let usable = link / 5 * 4
        guard var level = next else {
            let video = current?.videoBitrate ?? sourceBitrate ?? 0
            return sound > LibraryAudioPlanner.stereoCeiling && video + sound > usable ? current : nil
        }
        let least = min(sound, LibraryAudioPlanner.surroundCeiling)
        while (level.videoBitrate ?? 0) + least > usable,
              let lower = stepDown(from: level, sourceBitrate: sourceBitrate) {
            level = lower
        }
        return level
    }
}

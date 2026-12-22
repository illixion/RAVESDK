/*
 The picture a Jellyfin server sends for an asked-for video bitrate. A picture
 it encodes below the source's own bitrate is shrunk by a table of its own,
 whatever size is asked for: a requested size is only a ceiling. Players say so
 where it happens.
 */

public enum LibraryServerPicture {
    /// The widest picture Jellyfin encodes below a source's bitrate, or nil for
    /// no limit (`ResolutionNormalizer` and `ScaleBitrate` of 12.2; measured on
    /// the dev server: 6 Mbps H.264 came as 1280x720, 7.5 Mbps as 1920x1080).
    /// `codec` is what the server encodes, "h264" or "hevc"; HEVC keeps more.
    public static func widthLimit(videoBitrate: Int, codec: String, frameRate: Double) -> Int? {
        var factor = codec == "hevc" ? 1 / 0.6 : 1
        switch videoBitrate {
        case ...500_000: factor = max(factor, 4)
        case ...1_000_000: factor = max(factor, 3)
        case ...2_000_000: factor = max(factor, 2.5)
        case ...3_000_000: factor = max(factor, 2)
        case 30_000_000...: factor = 1
        default: break
        }
        let rate = frameRate > 0 ? frameRate : 30
        let scale = rate <= 30 ? 30 / rate : 1 / (rate / 30).squareRoot()
        let reference = (Double(videoBitrate) * factor).rounded() * scale
        let widths: [(Double, Int)] = [(365_000, 416), (730_000, 640), (1_100_000, 768), (3_000_000, 960),
                                       (6_000_000, 1280), (13_500_000, 1920), (28_000_000, 2560), (50_000_000, 3840)]
        return widths.first { reference <= $0.0 }?.1
    }

    /// The size sent for a `width`×`height` source encoded at `videoBitrate`:
    /// the source's, unless the table is narrower.
    public static func size(width: Int, height: Int, videoBitrate: Int, codec: String,
                            frameRate: Double) -> (width: Int, height: Int) {
        guard let limit = widthLimit(videoBitrate: videoBitrate, codec: codec, frameRate: frameRate),
              limit < width else { return (width, height) }
        return (limit, height * limit / width / 2 * 2)
    }
}

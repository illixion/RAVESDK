/// Which kind of sound a person asks a player for, independent of the
/// picture's quality level. A choice that a title or device can't meet falls
/// back to `automatic` and says why (`LibraryAudioPreferenceReason`).
public enum LibraryAudioPreference: String, Codable, CaseIterable, Sendable {
    /// The title's own track, untouched where the device decodes it, else
    /// converted without loss.
    case automatic
    /// Audio objects (Atmos, DTS:X) rendered as objects. A decoder that turns
    /// an object track into a fixed set of channels is not this.
    case objectAudio = "object"
    /// Nothing lost from the source: a lossless track, sent as it is or
    /// converted losslessly.
    case lossless
    /// A lossy version, at a fraction of the bandwidth: a lossy track the file
    /// already has, else one encoded from it.
    case compressed
    /// A plain 5.1 channel mix with no object metadata.
    case surround

    /// The key the choice is saved under.
    public static let defaultsKey = "library.audioFormat"
}

/// Why a preference isn't what plays.
public enum LibraryAudioPreferenceReason: String, Codable, Sendable {
    /// The title has objects but this build has no renderer for them.
    case noObjectRenderer = "no_object_renderer"
    /// The title's sound carries no objects.
    case noObjects = "no_objects"
    /// The title has objects but the server can't send them.
    case noObjectServer = "no_object_server"
    /// The title has no lossless sound to keep.
    case sourceLossy = "source_lossy"
    /// The title's sound has fewer than six channels.
    case sourceStereo = "source_stereo"
    /// The device has no decoder that could take it.
    case noDecoder = "no_decoder"
    /// The track the person picked can't meet it, though another could.
    case trackPicked = "track_picked"
    /// The connection is too slow for it.
    case network
}

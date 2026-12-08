import ImageIO
import Observation
import SwiftUI

/// Where a video's scrub-preview frames are: sprite sheets, each a grid of
/// small frames taken at a fixed interval. Jellyfin's trickplay images and
/// YouTube's storyboards are both exactly this, so a host describes its
/// sheets and `RAVEScrubPreviewLoader` does the rest.
public struct RAVEScrubSprites: Sendable {
    /// One frame's size in the sheet, in pixels.
    public var tileWidth: Int
    public var tileHeight: Int
    /// The grid of frames in one sheet.
    public var columns: Int
    public var rows: Int
    /// Frames in all the sheets together.
    public var frameCount: Int
    /// Seconds between two frames (above 0).
    public var interval: Double
    /// The image of sheet `index` (counting from 0).
    public var sheetURL: @Sendable (Int) -> URL
    /// Request headers every sheet is fetched with (an access token).
    public var headers: [String: String]

    public init(tileWidth: Int, tileHeight: Int, columns: Int, rows: Int, frameCount: Int, interval: Double,
                headers: [String: String] = [:], sheetURL: @escaping @Sendable (Int) -> URL) {
        self.tileWidth = tileWidth
        self.tileHeight = tileHeight
        self.columns = max(columns, 1)
        self.rows = max(rows, 1)
        self.frameCount = max(frameCount, 1)
        self.interval = interval > 0 ? interval : 10
        self.headers = headers
        self.sheetURL = sheetURL
    }

    var framesPerSheet: Int { columns * rows }
}

/// Fetches a video's sprite sheets as the scrubber asks for them and hands
/// back the frame under the finger. Observable: a frame that wasn't there
/// when asked for is, once its sheet arrives, because reading `frame(at:)`
/// tracks `revision`.
@MainActor
@Observable
public final class RAVEScrubPreviewLoader {
    public let sprites: RAVEScrubSprites
    private(set) var revision = 0
    @ObservationIgnored private var sheets: [Int: CGImage] = [:]
    @ObservationIgnored private var loading: Set<Int> = []
    @ObservationIgnored private var failed: Set<Int> = []
    @ObservationIgnored private var tasks: [Int: Task<Void, Never>] = [:]

    public init(sprites: RAVEScrubSprites) {
        self.sprites = sprites
    }

    deinit {
        for task in tasks.values { task.cancel() }
    }

    /// The frame at `seconds`: nil while its sheet is still on the way (it
    /// is asked for here, with the one after it) or if it can't be had.
    public func frame(at seconds: Double) -> CGImage? {
        _ = revision
        let index = min(max(Int(seconds / sprites.interval), 0), sprites.frameCount - 1)
        let sheet = index / sprites.framesPerSheet
        request(sheet)
        let next = sheet + 1
        if next * sprites.framesPerSheet < sprites.frameCount { request(next) }
        guard let image = sheets[sheet] else { return nil }
        let slot = index % sprites.framesPerSheet
        let rect = CGRect(x: (slot % sprites.columns) * sprites.tileWidth,
                          y: (slot / sprites.columns) * sprites.tileHeight,
                          width: sprites.tileWidth, height: sprites.tileHeight)
        return image.cropping(to: rect.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height)))
    }

    /// The aspect ratio of one frame.
    public var aspectRatio: CGFloat {
        sprites.tileHeight > 0 ? CGFloat(sprites.tileWidth) / CGFloat(sprites.tileHeight) : 16.0 / 9.0
    }

    private func request(_ sheet: Int) {
        guard sheets[sheet] == nil, !loading.contains(sheet), !failed.contains(sheet) else { return }
        loading.insert(sheet)
        var request = URLRequest(url: sprites.sheetURL(sheet))
        request.timeoutInterval = 30
        for (field, value) in sprites.headers { request.setValue(value, forHTTPHeaderField: field) }
        let sent = request
        tasks[sheet] = Task { [weak self] in
            let image = await Self.fetch(sent)
            guard !Task.isCancelled, let self else { return }
            self.loading.remove(sheet)
            self.tasks[sheet] = nil
            if let image { self.sheets[sheet] = image } else { self.failed.insert(sheet) }
            self.revision &+= 1
        }
    }

    private nonisolated static func fetch(_ request: URLRequest) async -> CGImage? {
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let source = CGImageSourceCreateWithData(data as CFData, nil)
        else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

private struct ScrubPreviewKey: EnvironmentKey {
    static let defaultValue: RAVEScrubPreviewLoader? = nil
}

extension EnvironmentValues {
    /// The scrub preview the player controls show above the scrubber.
    var raveScrubPreview: RAVEScrubPreviewLoader? {
        get { self[ScrubPreviewKey.self] }
        set { self[ScrubPreviewKey.self] = newValue }
    }
}

/// The picture above the scrubber while it is dragged: the frame at the
/// time under the finger, following it along the track.
private struct ScrubPreviewOverlay: ViewModifier {
    let seconds: Double?
    let duration: Double
    @Environment(\.raveScrubPreview) private var loader

    private static let height: CGFloat = 96

    func body(content: Content) -> some View {
        content.overlay(alignment: .topLeading) {
            if let loader, let seconds, duration > 0 {
                GeometryReader { geometry in
                    bubble(loader, seconds: seconds, trackWidth: geometry.size.width)
                }
                .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private func bubble(_ loader: RAVEScrubPreviewLoader, seconds: Double, trackWidth: CGFloat) -> some View {
        if let frame = loader.frame(at: seconds) {
            let width = Self.height * loader.aspectRatio
            let center = trackWidth * CGFloat(min(max(seconds / duration, 0), 1))
            let left = min(max(center - width / 2, 0), max(trackWidth - width, 0))
            Image(decorative: frame, scale: 1)
                .resizable()
                .scaledToFill()
                .frame(width: width, height: Self.height)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .bottom) {
                    Text(RAVEPlayerControlState.timecode(seconds))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(.bottom, 4)
                }
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.35), lineWidth: 1))
                .shadow(radius: 6)
                .offset(x: left, y: -(Self.height + 14))
                #if os(visionOS)
                .offset(z: 60)
                #endif
        }
    }
}

extension View {
    func scrubPreview(seconds: Double?, duration: Double) -> some View {
        modifier(ScrubPreviewOverlay(seconds: seconds, duration: duration))
    }
}

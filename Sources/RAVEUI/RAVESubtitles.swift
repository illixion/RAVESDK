@_exported import RAVEMediaCore
import CoreGraphics
import Foundation

#if canImport(SwiftUI)
import SwiftUI

/// The cues of `track` showing on the host's clock, handed to `content`.
///
/// `time` is sampled about 20 times a second and should return the film time
/// of the frame being shown; `content` re-renders only when the set changes.
public struct RAVESubtitleCues<Content: View>: View {
    private let track: RAVESubtitleTrack?
    private let time: @MainActor () -> Double
    private let content: ([RAVESubtitleCue]) -> Content
    @State private var showing: [RAVESubtitleCue] = []

    public init(track: RAVESubtitleTrack?, time: @escaping @MainActor () -> Double,
                @ViewBuilder content: @escaping ([RAVESubtitleCue]) -> Content) {
        self.track = track
        self.time = time
        self.content = content
    }

    public var body: some View {
        content(showing)
            .task(id: track?.id) {
                guard let track else {
                    showing = []
                    return
                }
                while !Task.isCancelled {
                    let current = track.cues(at: time())
                    if current != showing { showing = current }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
    }
}

/// Draws a subtitle track over a picture, following the host's clock.
///
/// `pictureAspect` (width / height) places the text inside an aspect-fitted
/// picture rather than in a letterbox bar; leave it nil when the view is the
/// picture's own size. `bottomInset` keeps the lower cues (and bitmaps in the
/// picture's lower half) clear of controls over the picture's bottom; a cue
/// placed at the top stays where it is (lifting the whole overlay pushed
/// those past the top edge). Never takes hits.
public struct RAVESubtitleOverlay: View {
    private let track: RAVESubtitleTrack?
    private let pictureAspect: CGFloat?
    private let bottomInset: CGFloat
    private let time: @MainActor () -> Double
    @Environment(\.raveSubtitleStyle) private var style

    public init(track: RAVESubtitleTrack?, pictureAspect: CGFloat? = nil, bottomInset: CGFloat = 0,
                time: @escaping @MainActor () -> Double) {
        self.track = track
        self.pictureAspect = pictureAspect
        self.bottomInset = max(0, bottomInset)
        self.time = time
    }

    public var body: some View {
        GeometryReader { geometry in
            let picture = Self.fittedRect(in: geometry.size, aspect: pictureAspect)
            let fontSize = Self.fontSize(forPictureHeight: picture.height)
            RAVESubtitleCues(track: track, time: time) { showing in
                let text = showing.filter { $0.image == nil }
                ZStack(alignment: .topLeading) {
                    VStack(spacing: 0) {
                        block(text.filter { $0.placement == .top }, fontSize: fontSize)
                        Spacer(minLength: 0)
                        block(text.filter { $0.placement == .bottom }, fontSize: fontSize)
                            .padding(.bottom, bottomInset)
                    }
                    .padding(.vertical, picture.height * 0.05 * style.marginScale)
                    .frame(width: picture.width, height: picture.height)
                    ForEach(showing.compactMap(\.image), id: \.id) { image in
                        // Lifted only in the lower half, and never past the top.
                        let lift = image.frame.midY > 0.5 ? min(bottomInset, image.frame.minY * picture.height) : 0
                        RAVESubtitleBitmap(image: image)
                            .frame(width: image.frame.width * picture.width, height: image.frame.height * picture.height)
                            .offset(x: image.frame.minX * picture.width, y: image.frame.minY * picture.height - lift)
                    }
                }
                .frame(width: picture.width, height: picture.height, alignment: .topLeading)
                .position(x: picture.midX, y: picture.midY)
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func block(_ cues: [RAVESubtitleCue], fontSize: CGFloat) -> some View {
        if !cues.isEmpty {
            RAVESubtitleText(cues: cues, fontSize: fontSize)
        }
    }

    /// About a twentieth of the picture's height: 36 pt in a 720 pt visionOS
    /// window, 54 pt on a 1080 pt TV, 19 pt across a landscape phone.
    static func fontSize(forPictureHeight height: CGFloat) -> CGFloat {
        min(max(height * 0.05, 15), 64)
    }

    static func fittedRect(in size: CGSize, aspect: CGFloat?) -> CGRect {
        guard let aspect, aspect > 0, size.width > 0, size.height > 0 else { return CGRect(origin: .zero, size: size) }
        if size.width / size.height > aspect {
            let width = size.height * aspect
            return CGRect(x: (size.width - width) / 2, y: 0, width: width, height: size.height)
        }
        let height = size.width / aspect
        return CGRect(x: 0, y: (size.height - height) / 2, width: size.width, height: height)
    }
}

/// A bitmap subtitle, decoded off the main thread when it first shows.
public struct RAVESubtitleBitmap: View {
    private let image: RAVESubtitleImage
    @State private var decoded: (id: Int, image: CGImage)?

    public init(image: RAVESubtitleImage) {
        self.image = image
    }

    public var body: some View {
        ZStack {
            if let decoded, decoded.id == image.id {
                Image(decorative: decoded.image, scale: 1)
                    .resizable()
                    .interpolation(.high)
            }
        }
        .task(id: image.id) {
            let image = self.image
            if let cg = await Task.detached(priority: .userInitiated, operation: { image.makeImage() }).value {
                decoded = (image.id, cg)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Subtitles on a panel of their own rather than over the picture: for a
/// stereo picture, where text drawn over it would have to win a depth
/// contest with the scene. Every cue is shown in start order whatever its
/// placement, and the panel keeps room for `reservedLines` so it doesn't
/// jump in size as cues come and go.
public struct RAVESubtitlePanel: View {
    private let track: RAVESubtitleTrack?
    private let fontSize: CGFloat
    private let reservedLines: Int
    private let time: @MainActor () -> Double
    @Environment(\.raveSubtitleStyle) private var style

    public init(track: RAVESubtitleTrack?, fontSize: CGFloat = 30, reservedLines: Int = 2,
                time: @escaping @MainActor () -> Double) {
        self.track = track
        self.fontSize = fontSize
        self.reservedLines = reservedLines
        self.time = time
    }

    public var body: some View {
        RAVESubtitleCues(track: track, time: time) { showing in
            ZStack(alignment: .top) {
                if showing.contains(where: { $0.image == nil }) {
                    RAVESubtitleText(cues: showing, fontSize: fontSize)
                }
                // Bitmaps keep their shape, and all of them one scale: each
                // is as tall as its share of the picture says, a typical
                // line being one text line. Fitting each to one line's
                // height drew a two-line caption's lettering at half the
                // size of a one-line one (PGS, device 2026-11-01).
                VStack(spacing: fontSize * 0.15) {
                    ForEach(showing.compactMap(\.image), id: \.id) { image in
                        RAVESubtitleBitmap(image: image)
                            .aspectRatio(contentMode: .fit)
                            .frame(height: bitmapHeight(image))
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: CGFloat(reservedLines) * fontSize * CGFloat(max(style.sizeScale, 1)) * 1.45, alignment: .top)
        }
        .allowsHitTesting(false)
    }

    /// A subtitle line's share of the picture's height in a bitmap track
    /// (lettering and outline; ~60 px at 1080p).
    static let bitmapLineFraction: CGFloat = 0.055

    /// `image`'s height on the panel: its lines at one text line each, at
    /// most the reserved lines (a taller caption shrinks to fit).
    private func bitmapHeight(_ image: RAVESubtitleImage) -> CGFloat {
        let line = fontSize * 1.45
        let lines = max(image.frame.height, 0.01) / Self.bitmapLineFraction
        return min(lines, CGFloat(max(reservedLines, 1))) * line
    }
}

/// One group of simultaneous cues in the host's `raveSubtitleStyle`: by
/// default white on a translucent black plate, as on Apple players.
/// `fontSize` is the standard size; the style's scale applies on top.
public struct RAVESubtitleText: View {
    private let cues: [RAVESubtitleCue]
    private let fontSize: CGFloat
    @Environment(\.raveSubtitleStyle) private var style

    public init(cues: [RAVESubtitleCue], fontSize: CGFloat) {
        self.cues = cues
        self.fontSize = fontSize
    }

    public var body: some View {
        let size = fontSize * CGFloat(style.sizeScale)
        VStack(spacing: size * 0.15) {
            ForEach(Array(cues.filter { $0.image == nil }.enumerated()), id: \.offset) { _, cue in
                style.edged(
                    Text(cue.text)
                        .font(.system(size: size, weight: style.weight.swiftUI, design: style.design.swiftUI))
                        .foregroundStyle(style.textColor.color.opacity(style.textOpacity))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true),
                    fontSize: size)
                    .padding(.horizontal, size * 0.4)
                    .padding(.vertical, size * 0.12)
                    .background(style.backgroundColor.color.opacity(style.backgroundOpacity),
                                in: RoundedRectangle(cornerRadius: size * 0.2))
            }
        }
        .padding(.horizontal, size)
        .accessibilityIdentifier("rave.subtitles")
    }
}
#endif

import AVFoundation
import Foundation
import os
import QuartzCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif
#if os(tvOS) || os(visionOS)
import AVKit
#endif

/// How far above SDR white the display goes, as a multiple of it: the
/// ceiling HDR highlights are rolled off to.
///
/// Two numbers matter, and they differ on iOS and macOS. **Potential** is the
/// most the screen can ever show (an iPhone's 8×, an XDR panel's 16×): decode
/// to it, so no highlight the screen could show is thrown away. **Current**
/// is what it can show right now, which falls as brightness rises or the room
/// gets brighter: a `CAMetalLayer` clips everything above it (Core Animation
/// tone-maps only plain layers' images), so a Metal view rolls its highlights
/// off to it on every draw (WWDC23 10181, WWDC22 10113). visionOS reports
/// neither, and gets the measured window value for both.
public enum RAVEDisplayHeadroom {
    /// visionOS reports no headroom, so this was measured in a window on the
    /// headset (2026-10-27, Convolution's `photoHDRTest`): small highlights
    /// keep brightening to about 3-4× SDR white, window-filling ones stop at
    /// about 2.5-3× (a brightness limiter).
    public static let measuredVisionWindow = 2.5

    /// The most the main display can show: the measured value on visionOS,
    /// the screen's own answer on iOS and macOS (1 on an SDR screen), and 1
    /// on tvOS, where the TV's mode does the work. Reading it also refreshes
    /// `lastKnownPotential`.
    @MainActor public static var potential: Double {
        #if os(visionOS)
        let value = measuredVisionWindow
        #elseif os(iOS)
        let value = Double(UIScreen.main.potentialEDRHeadroom)
        #elseif os(macOS)
        let value = Double(NSScreen.main?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)
        #else
        let value = 1.0
        #endif
        snapshot.withLock { $0 = max(value, 1) }
        return max(value, 1)
    }

    /// `potential` as last read on the main actor, for decoders running off
    /// it. Before the first read it is the visionOS measurement, which is
    /// what every platform used until 2026-11-13; call `refresh()` at launch
    /// and when a scene becomes active so it follows the screen.
    public static var lastKnownPotential: Double {
        snapshot.withLock { $0 }
    }

    /// Re-reads `potential` (screen changes, a display plugged in).
    @MainActor public static func refresh() { _ = potential }

    private static let snapshot = OSAllocatedUnfairLock(initialState: measuredVisionWindow)

    #if os(iOS) || os(visionOS) || os(tvOS)
    /// What the screen showing `view` can show right now (see the type's
    /// note). Read it each time you draw: it moves with brightness.
    @MainActor public static func current(for view: UIView) -> Double {
        #if os(visionOS)
        return measuredVisionWindow
        #elseif os(iOS)
        let screen = view.window?.windowScene?.screen ?? UIScreen.main
        return max(Double(screen.currentEDRHeadroom), 1)
        #else
        return 1
        #endif
    }
    #elseif os(macOS)
    /// What the screen showing `view` can show right now (see the type's
    /// note). Read it each time you draw: it moves with brightness.
    @MainActor public static func current(for view: NSView) -> Double {
        let screen = view.window?.screen ?? NSScreen.main
        return max(Double(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1), 1)
    }
    #endif
}

/// What a layer showing HDR video needs that it doesn't do for itself.
public enum RAVEHDRLayer {
    /// Lets `layer` (an `AVSampleBufferDisplayLayer`, `AVPlayerLayer` or
    /// `CAMetalLayer`) show HDR as HDR. On macOS and iOS 26 a layer's dynamic
    /// range defaults to `.standard`, which tone-maps HDR10 and Dolby Vision
    /// down to SDR. On visionOS the property changes nothing (tried, any
    /// value); there the window's display criteria do the work
    /// (`raveDisplayCriteria`).
    public static func allowHDR(on layer: CALayer) {
        #if os(macOS) || os(iOS)
        if #available(macOS 26, iOS 26, *) {
            layer.preferredDynamicRange = .high
        }
        #endif
    }
}

#if os(tvOS) || os(visionOS)
public extension View {
    /// States what video this view's window shows, to its display manager.
    /// On visionOS that is how a player that isn't AVKit's declares HDR
    /// video: without it a layer's HDR picture shows at full brightness
    /// while paused and is dimmed as a whole once it plays. On tvOS it is
    /// what switches the TV's mode. `format` must carry the HDR static
    /// metadata (mastering display and content light level) as well as the
    /// colour tags, and `refreshRate` should be the standard rate (23.976,
    /// not a measured 23.975). Nil criteria take the statement back.
    func raveDisplayCriteria(format: CMFormatDescription?, refreshRate: Double) -> some View {
        raveDisplayCriteria(format.map { AVDisplayCriteria(refreshRate: Float(refreshRate), formatDescription: $0) })
    }

    func raveDisplayCriteria(_ criteria: AVDisplayCriteria?) -> some View {
        background { RAVEDisplayCriteriaHost(criteria: criteria).frame(width: 1, height: 1).allowsHitTesting(false) }
    }
}

/// Display criteria one view states to the window it is in. Each view
/// that states criteria owns one, and calls `update` when the criteria
/// change and from `didMoveToWindow`. It takes its statement back when the
/// criteria become nil or the view leaves the window, but never clears
/// criteria another player in the same window has stated since: two players
/// share a window when the flat picture hands over to the 3D one, and the
/// one leaving used to clear the arriving one's statement, so the picture
/// was dimmed as it played.
@MainActor public final class RAVEDisplayCriteriaStatement {
    private weak var window: UIWindow?
    private var stated: AVDisplayCriteria?

    public init() {}

    public func update(_ criteria: AVDisplayCriteria?, in window: UIWindow?) {
        if let previous = self.window, previous !== window { takeBack(from: previous) }
        self.window = window
        guard let window else { return }
        if let criteria {
            guard window.avDisplayManager.preferredDisplayCriteria != criteria else {
                stated = criteria
                return
            }
            window.avDisplayManager.preferredDisplayCriteria = criteria
            stated = criteria
            RAVEMediaLog.hdr.info("Display criteria stated (matching \(window.avDisplayManager.isDisplayCriteriaMatchingEnabled, privacy: .public))")
        } else {
            takeBack(from: window)
        }
    }

    private func takeBack(from window: UIWindow) {
        guard let stated else { return }
        if window.avDisplayManager.preferredDisplayCriteria == stated {
            window.avDisplayManager.preferredDisplayCriteria = nil
            RAVEMediaLog.hdr.info("Display criteria taken back")
        }
        self.stated = nil
    }
}

/// Hands display criteria to the window it sits in, through a
/// `RAVEDisplayCriteriaStatement`.
public struct RAVEDisplayCriteriaHost: UIViewRepresentable {
    let criteria: AVDisplayCriteria?

    public init(criteria: AVDisplayCriteria?) { self.criteria = criteria }

    public func makeUIView(context: Context) -> CriteriaView { CriteriaView() }

    public func updateUIView(_ view: CriteriaView, context: Context) {
        view.criteria = criteria
    }

    public static func dismantleUIView(_ view: CriteriaView, coordinator: ()) {
        view.criteria = nil
    }

    public final class CriteriaView: UIView {
        private let statement = RAVEDisplayCriteriaStatement()
        var criteria: AVDisplayCriteria? {
            didSet { statement.update(criteria, in: window) }
        }

        public override func didMoveToWindow() {
            super.didMoveToWindow()
            statement.update(criteria, in: window)
        }
    }
}
#endif

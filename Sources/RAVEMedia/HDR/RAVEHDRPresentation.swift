import AVFoundation
import Foundation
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
public enum RAVEDisplayHeadroom {
    /// visionOS reports no headroom, so this was measured in a window on the
    /// headset (2026-10-27, Convolution's `photoHDRTest`): small highlights
    /// keep brightening to about 3-4× SDR white, window-filling ones stop at
    /// about 2.5-3× (a brightness limiter).
    public static let measuredVisionWindow = 2.5

    /// The most the main display can show: the measured value on visionOS,
    /// the screen's own answer on iOS and macOS (1 on an SDR screen), and 1
    /// on tvOS, where the TV's mode does the work.
    @MainActor public static var potential: Double {
        #if os(visionOS)
        measuredVisionWindow
        #elseif os(iOS)
        Double(UIScreen.main.potentialEDRHeadroom)
        #elseif os(macOS)
        Double(NSScreen.main?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)
        #else
        1
        #endif
    }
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

/// Hands display criteria to the window it sits in, and takes them back when
/// it leaves, without clearing criteria another player in the same window
/// has stated since.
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
        var criteria: AVDisplayCriteria? {
            didSet { apply() }
        }
        private weak var criteriaWindow: UIWindow?
        private var stated: AVDisplayCriteria?

        public override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        private func apply() {
            if let criteriaWindow, criteriaWindow !== window { takeBack(from: criteriaWindow) }
            criteriaWindow = window
            guard let window else { return }
            if let criteria {
                window.avDisplayManager.preferredDisplayCriteria = criteria
                stated = criteria
            } else {
                takeBack(from: window)
            }
        }

        private func takeBack(from window: UIWindow) {
            guard let stated else { return }
            if window.avDisplayManager.preferredDisplayCriteria == stated {
                window.avDisplayManager.preferredDisplayCriteria = nil
            }
            self.stated = nil
        }
    }
}
#endif

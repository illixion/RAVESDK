//
//  RAVEVolumeFit.swift
//  RAVEUI
//
//  How a model is sized and placed inside a volumetric window, and the size
//  picker that goes with it. Lifted from spatial-ai-character (its character
//  preview and rig harness windows) when AnythingUSDZ's model preview became
//  the second consumer.
//
//  spatial-ai-character's two 3D windows once had their own copies and they
//  disagreed: one fitted to the volume, the other normalised to exactly 1 m and
//  placed the feet with a constant that assumed one volume size. So a ruler
//  read 1 m whatever the size picker said, and enlarging the window left the
//  model hanging in mid-air. One implementation, used by every window.
//

#if canImport(RealityKit)
import RealityKit
import SwiftUI

/// How big to draw a model in a volume.
public enum RAVEModelSize: String, CaseIterable, Identifiable, Sendable {
    /// The size the model was authored at. visionOS units are real metres, so
    /// this is what a ruler measures: the only setting that answers "how big
    /// is this really".
    case life
    case half
    /// Fill the volume, whatever the model's own size.
    case fit

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .life: return "Life size"
        case .half: return "50%"
        case .fit: return "Fit"
        }
    }

    /// `nil` means "whatever fills the volume".
    public var scale: Float? {
        switch self {
        case .life: return 1
        case .half: return 0.5
        case .fit: return nil
        }
    }
}

@available(tvOS 26.0, *)
public struct RAVEVolumeFit: Equatable, Sendable {
    /// The scale actually applied, after clamping to the volume.
    public var scale: Float
    /// Where to put the model so its base is on the volume floor.
    public var position: SIMD3<Float>
    /// The chosen size did not fit and was reduced.
    public var clamped: Bool
    /// The model's height in metres as it is being drawn.
    public var drawnHeight: Float

    public init(scale: Float, position: SIMD3<Float>, clamped: Bool, drawnHeight: Float) {
        self.scale = scale
        self.position = position
        self.clamped = clamped
        self.drawnHeight = drawnHeight
    }

    /// What stays in the middle of the floor.
    public enum Anchor: Sendable {
        /// The model's own origin: right for a character, whose origin is
        /// between its feet and whose bounds shift as it moves (a tail, an arm).
        case origin
        /// The middle of the model's footprint: right for a prop or a scan,
        /// whose origin can be anywhere.
        case footprintCenter
    }

    /// - Parameters:
    ///   - model: the model's bounds at scale 1.
    ///   - volume: the window's volume, in the same space.
    ///
    /// A volume clips its contents, so a size that does not fit cannot be
    /// honoured: it is clamped, and `clamped` says so rather than quietly
    /// drawing something smaller than the label claims.
    public static func compute(model: BoundingBox, volume: BoundingBox, size: RAVEModelSize,
                               anchor: Anchor = .origin) -> RAVEVolumeFit {
        let height = max(model.extents.y, 0.01)
        let footprint = max(max(model.extents.x, model.extents.z), 0.01)
        let fitting = min(volume.extents.y / height,
                          min(volume.extents.x, volume.extents.z) / footprint)
        let wanted = size.scale ?? fitting
        let scale = min(wanted, fitting)
        var x: Float = 0, z: Float = 0
        if anchor == .footprintCenter {
            let center = (model.min + model.max) / 2
            x = (volume.min.x + volume.max.x) / 2 - center.x * scale
            z = (volume.min.z + volume.max.z) / 2 - center.z * scale
        }
        return RAVEVolumeFit(
            scale: scale,
            // Base on the floor, not centred vertically: a character floating in
            // the middle of its box is what looks wrong when the window is resized.
            position: SIMD3(x, volume.min.y - model.min.y * scale, z),
            clamped: wanted > fitting * 1.01,
            drawnHeight: height * scale)
    }

    /// Applies a fit to an entity, measuring it at scale 1 and the origin first.
    ///
    /// The bounds are measured in the parent's space, which includes the
    /// entity's own position, so the position is reset before measuring. (The
    /// copy this was lifted from reset only the scale, so each call measured the
    /// previous call's placement and every second call put the model back.)
    ///
    /// `volume` is in scene space, as `content.convert(proxy.frame(in: .local),
    /// from: .local, to: .scene)` gives it. It is moved into the entity's parent's
    /// space before fitting, since that is where the position is set: a volumetric
    /// RealityView's content root is not at the scene's origin (in a visionOS 27
    /// volume the scene's box ran 0 to 0.6 m deep while the root sat at its
    /// middle), and centring a footprint in the wrong space pushed AnythingUSDZ's
    /// model half out of its volume (2026-11-15).
    ///
    /// `yaw` (radians about the vertical axis, see `RAVEModelTurnControls`) turns
    /// the entity first, so the fit measures the turned model: it stays inside the
    /// volume and on its floor whichever way it faces. `nil` leaves the
    /// orientation as it is.
    @MainActor
    @discardableResult
    public static func apply(to entity: Entity, in volume: BoundingBox, size: RAVEModelSize,
                             anchor: Anchor = .origin, yaw: Float? = nil) -> RAVEVolumeFit {
        if let yaw { entity.orientation = simd_quatf(angle: yaw, axis: [0, 1, 0]) }
        entity.scale = .one
        entity.position = .zero
        var space = volume
        if let parent = entity.parent {
            let a = parent.convert(position: volume.min, from: nil)
            let b = parent.convert(position: volume.max, from: nil)
            space = BoundingBox(min: pointwiseMin(a, b), max: pointwiseMax(a, b))
        }
        let model = entity.visualBounds(relativeTo: entity.parent)
        let fit = compute(model: model, volume: space, size: size, anchor: anchor)
        entity.scale = SIMD3<Float>(repeating: fit.scale)
        entity.position = fit.position
        return fit
    }
}

/// The size picker a 3D window puts in its ornament or toolbar, with the
/// height being drawn beside it (orange when the volume is too small for it).
@available(tvOS 26.0, *)
public struct RAVEModelSizePicker: View {
    @Binding var size: RAVEModelSize
    var fit: RAVEVolumeFit?

    public init(size: Binding<RAVEModelSize>, fit: RAVEVolumeFit?) {
        self._size = size
        self.fit = fit
    }

    public var body: some View {
        HStack(spacing: 8) {
            Picker("Size", selection: $size) {
                ForEach(RAVEModelSize.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            // An ornament offers little width; without this the label wrapped a
            // letter per line beside other controls (AnythingUSDZ's volume, 2026-11-15).
            .fixedSize()

            if let fit {
                Text(Self.length(fit.drawnHeight))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(fit.clamped ? Color.orange : Color.secondary)
                    .help(fit.clamped
                          ? "The volume is too short for this size: make the window taller."
                          : "How tall the model is being drawn.")
            }
        }
    }

    static func length(_ metres: Float) -> String {
        metres >= 1 ? String(format: "%.2f m", metres) : String(format: "%.0f cm", metres * 100)
    }
}
#endif

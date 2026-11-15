//
//  RAVEModelTurn.swift
//  RAVEUI
//
//  Turning a model in a volumetric window: drag it round, or step it with the
//  buttons in the window's ornament. Goes with RAVEVolumeFit, whose `apply(…, yaw:)`
//  turns the model before fitting it, so it stays centred on the floor however it
//  faces. Added for AnythingUSDZ's model preview and spatial-ai-character's
//  character preview, which share the rest of their volume through RAVEVolumeFit.
//

#if canImport(RealityKit)
import RealityKit
import SwiftUI

@available(iOS 18.0, macOS 15.0, tvOS 26.0, *)
public enum RAVEModelTurn {
    /// One button press: an eighth of a turn.
    public static let step: Float = .pi / 4

    /// Radians per point of drag: dragging across a 0.6 m volume turns it about once.
    public static let radiansPerPoint: Float = 0.01

    /// `yaw` after a turn of `angle`, snapped to the nearest step so a mix of drags
    /// and presses lines up again.
    public static func turned(_ yaw: Float, by angle: Float) -> Float {
        ((yaw + angle) / step).rounded() * step
    }

    /// Makes a loaded model something a drag can land on: a box around its visual
    /// bounds (in its own space, so it scales and turns with it), an input target and
    /// the hover highlight. Call once, before the model is fitted.
    @MainActor
    public static func makeTurnable(_ entity: Entity) {
        let bounds = entity.visualBounds(relativeTo: entity)
        guard bounds.extents.x > 0 || bounds.extents.y > 0 || bounds.extents.z > 0 else { return }
        entity.components.set(CollisionComponent(shapes: [
            ShapeResource.generateBox(size: bounds.extents).offsetBy(translation: bounds.center),
        ]))
        entity.components.set(InputTargetComponent())
        #if os(visionOS)
        entity.components.set(HoverEffectComponent())
        #endif
    }
}

#if os(visionOS)
extension View {
    /// Turns the model under a drag: a horizontal drag on any entity made turnable
    /// with `RAVEModelTurn.makeTurnable` changes `yaw` (radians about the vertical
    /// axis; pass it to `RAVEVolumeFit.apply(…, yaw:)`).
    public func raveModelTurnGesture(yaw: Binding<Float>) -> some View {
        modifier(RAVEModelTurnGesture(yaw: yaw))
    }
}

private struct RAVEModelTurnGesture: ViewModifier {
    @Binding var yaw: Float
    @State private var atStart: Float?

    func body(content: Content) -> some View {
        content.gesture(
            DragGesture(minimumDistance: 4)
                .targetedToAnyEntity()
                .onChanged { value in
                    let start = atStart ?? yaw
                    atStart = start
                    yaw = start + Float(value.translation.width) * RAVEModelTurn.radiansPerPoint
                }
                .onEnded { _ in atStart = nil }
        )
    }
}
#endif

/// Turn left, face front, turn right: the buttons a 3D window puts in its ornament
/// beside `RAVEModelSizePicker`.
@available(iOS 18.0, macOS 15.0, tvOS 26.0, *)
public struct RAVEModelTurnControls: View {
    @Binding var yaw: Float

    public init(yaw: Binding<Float>) {
        self._yaw = yaw
    }

    public var body: some View {
        HStack(spacing: 4) {
            Button("Turn Left", systemImage: "rotate.left") {
                yaw = RAVEModelTurn.turned(yaw, by: RAVEModelTurn.step)
            }
            .help("Turn it an eighth of a turn to the left")
            Button("Face Front", systemImage: "arrow.counterclockwise") { yaw = 0 }
                .disabled(yaw == 0)
                .help("Turn it back to face you")
            Button("Turn Right", systemImage: "rotate.right") {
                yaw = RAVEModelTurn.turned(yaw, by: -RAVEModelTurn.step)
            }
            .help("Turn it an eighth of a turn to the right")
        }
        .labelStyle(.iconOnly)
        #if os(visionOS)
        .buttonBorderShape(.circle)
        #endif
    }
}
#endif

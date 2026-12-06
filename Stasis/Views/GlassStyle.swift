import AppKit
import SwiftUI

/// One layer-backed NSVisualEffectView per card.
///
/// The macOS 26 Liquid Glass API was removed so the same frosted-glass
/// surface renders on Sonoma without extra material, gradient and shadow
/// blending passes. A
/// single visual-effect view is also considerably cheaper to composite while
/// the power-flow animation is running.
private struct FrostedGlassSurface: NSViewRepresentable {
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = false
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = .popover
        view.layer?.cornerRadius = cornerRadius
    }
}

private struct StasisFrostModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let cornerRadius: CGFloat
    let tint: Color?
    let interactive: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape =
            RoundedRectangle(
                cornerRadius: cornerRadius,
                style: .continuous
            )

        content
            .background {
                if reduceTransparency {
                    shape
                        .fill(Color(nsColor: .windowBackgroundColor))
                } else {
                    ZStack {
                        FrostedGlassSurface(cornerRadius: cornerRadius)
                        if let tint {
                            shape
                                .fill(tint.opacity(0.10))
                        }
                    }
                    .clipShape(shape)
                }
            }
            .overlay {
                shape
                    .strokeBorder(
                        Color.primary.opacity(0.08),
                        lineWidth: 0.6
                    )
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func stasisGlass(
        cornerRadius: CGFloat = 16,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(
            StasisFrostModifier(
                cornerRadius: cornerRadius,
                tint: tint,
                interactive: interactive
            )
        )
    }
}

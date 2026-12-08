import SwiftUI

/// Paints only the background, leaving each control's native style, hit area and focus behavior intact.
private struct ToolbarHoverBackground: ViewModifier {
    var cornerRadius: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.white.opacity(0.07))
                    .opacity(hovering && isEnabled ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: hovering && isEnabled)
                    .allowsHitTesting(false)
            }
            .onHover { hovering = $0 }
            .onDisappear { hovering = false }
    }
}

extension View {
    func toolbarHoverBackground(cornerRadius: CGFloat = 7) -> some View {
        modifier(ToolbarHoverBackground(cornerRadius: cornerRadius))
    }
}

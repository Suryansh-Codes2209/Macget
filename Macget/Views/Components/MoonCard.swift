import SwiftUI

/// A flat card lit from above: raised-to-surface gradient, a hairline stroke,
/// a white inner top highlight and a soft drop shadow. Opaque, never glass.
struct MoonCardBackground: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast
    var radius: CGFloat = Theme.Radius.card
    var lifted = false
    var strokeColor: Color? = nil

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                shape.fill(theme.cardGradient)
                    .overlay(alignment: .top) {
                        // Inner top highlight: a 1 pt white line just inside the edge.
                        shape.inset(by: 0.5)
                            .stroke(LinearGradient(colors: [theme.highlight, .clear],
                                                   startPoint: .top, endPoint: .init(x: 0.5, y: 0.08)),
                                    lineWidth: 1)
                    }
                    .shadow(color: theme.shadow.opacity(lifted ? 0.9 : 0.55),
                            radius: lifted ? 12 : 9, y: lifted ? 10 : 8)
            }
            .overlay {
                shape.strokeBorder(strokeColor ?? (contrast == .increased ? theme.text.opacity(0.3) : theme.stroke),
                                   lineWidth: 1)
            }
    }
}

extension View {
    func moonCard(radius: CGFloat = Theme.Radius.card, lifted: Bool = false, stroke: Color? = nil) -> some View {
        modifier(MoonCardBackground(radius: radius, lifted: lifted, strokeColor: stroke))
    }
}

import SwiftUI

/// The three button weights: primary (ink fill), secondary (raised, stroked)
/// and ghost (text only).
struct MoonButtonStyle: ButtonStyle {
    enum Weight { case primary, secondary, ghost }
    let weight: Weight
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        MoonButtonBody(configuration: configuration, weight: weight, compact: compact)
    }
}

private struct MoonButtonBody: View {
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    let configuration: ButtonStyleConfiguration
    let weight: MoonButtonStyle.Weight
    let compact: Bool
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
        configuration.label
            .font(Theme.Typeface.button)
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, compact ? 9 : 12)
            .padding(.vertical, compact ? 4 : 6)
            .background {
                switch weight {
                case .primary:
                    shape.fill(theme.ink)
                        .overlay(alignment: .top) {
                            shape.inset(by: 0.5).stroke(
                                LinearGradient(colors: [.white.opacity(0.18), .clear],
                                               startPoint: .top, endPoint: .init(x: 0.5, y: 0.2)), lineWidth: 1)
                        }
                        .shadow(color: theme.shadow, radius: 4, y: 3)
                case .secondary:
                    shape.fill(theme.raised).overlay(shape.strokeBorder(theme.stroke, lineWidth: 1))
                case .ghost:
                    shape.fill(hovering ? theme.raised.opacity(0.7) : .clear)
                }
            }
            .contentShape(shape)
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.45)
            .onHover { hovering = $0 }
    }

    private var foreground: Color {
        switch weight {
        case .primary:   return theme.onInk
        case .secondary: return theme.text
        case .ghost:     return hovering ? theme.text : theme.muted
        }
    }
}

extension ButtonStyle where Self == MoonButtonStyle {
    static func moon(_ weight: MoonButtonStyle.Weight, compact: Bool = false) -> MoonButtonStyle {
        MoonButtonStyle(weight: weight, compact: compact)
    }
}

import SwiftUI

/// The three button weights, as in the mockup: primary (the one blue, white
/// text), secondary (white sheet with a hairline) and ghost (text only).
/// Buttons are 28 pt tall with a 7 pt radius; `small` is the 26 pt list button.
struct AppButtonStyle: ButtonStyle {
    enum Weight { case primary, secondary, ghost }
    let weight: Weight
    var small = false

    func makeBody(configuration: Configuration) -> some View {
        AppButtonBody(configuration: configuration, weight: weight, small: small)
    }
}

private struct AppButtonBody: View {
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    let configuration: ButtonStyleConfiguration
    let weight: AppButtonStyle.Weight
    let small: Bool
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
        configuration.label
            .labelStyle(AppButtonLabelStyle())
            .font(small ? Theme.Typeface.smallButton : Theme.Typeface.button)
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, small ? 10 : 12)
            .frame(minWidth: small ? 80 : nil)
            .frame(height: small ? 26 : Theme.Size.buttonHeight)
            .background {
                switch weight {
                case .primary:
                    shape.fill(theme.blue.opacity(configuration.isPressed ? 0.85 : 1))
                case .secondary:
                    shape.fill(hovering ? theme.sheet2 : theme.sheet)
                        .overlay(shape.strokeBorder(theme.hair, lineWidth: 1))
                case .ghost:
                    shape.fill(hovering ? theme.fg.opacity(0.06) : .clear)
                }
            }
            .contentShape(shape)
            .opacity(isEnabled ? (configuration.isPressed && weight != .primary ? 0.75 : 1) : 0.45)
            .onHover { hovering = $0 }
    }

    private var foreground: Color {
        switch weight {
        case .primary:   return theme.onBlue
        case .secondary: return theme.fg
        case .ghost:     return theme.fg2
        }
    }
}

/// Icon then title, 6 pt apart, the icon a touch smaller than the text.
private struct AppButtonLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

extension ButtonStyle where Self == AppButtonStyle {
    static func app(_ weight: AppButtonStyle.Weight, small: Bool = false) -> AppButtonStyle {
        AppButtonStyle(weight: weight, small: small)
    }
}

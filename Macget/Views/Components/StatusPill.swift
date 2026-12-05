import SwiftUI

/// A status pill: tinted from its own ink (10% fill, 22% border) with a 6 pt
/// dot. The dot breathes only while bytes are moving.
struct StatusPill: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    let state: PillState

    private var tint: Color {
        switch state {
        case .downloading, .merging, .preparing: return theme.ink
        case .done:                              return theme.ok
        case .failed:                            return theme.err
        case .paused, .waiting:                  return theme.pause
        case .seeding:                           return theme.ink2
        case .queued, .cancelled:                return theme.muted
        }
    }

    /// `ink2` misses AA on Day surfaces, so the Seeding label reads in `text`.
    private var labelColor: Color { state == .seeding ? theme.text : tint }

    var body: some View {
        HStack(spacing: 6) {
            BreathingDot(color: tint, breathes: state.isLive && motion.allowsLoop(.dotBreathe))
            Text(state.label)
                .font(Theme.Typeface.pill)
                .foregroundStyle(labelColor)
        }
        .padding(.leading, 8)
        .padding(.trailing, 9)
        .padding(.vertical, 3)
        .background(Capsule().fill(tint.opacity(0.10)))
        .overlay(Capsule().strokeBorder(tint.opacity(0.22), lineWidth: 1))
        .fixedSize()
        .animation(motion.animation(.pillChange), value: state)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.label)
    }
}

private struct BreathingDot: View {
    let color: Color
    let breathes: Bool

    var body: some View {
        if breathes {
            PhaseAnimator([1.0, 0.35]) { opacity in
                Circle().fill(color).frame(width: 6, height: 6).opacity(opacity)
            } animation: { _ in .easeInOut(duration: 0.9) }
        } else {
            Circle().fill(color).frame(width: 6, height: 6)
        }
    }
}

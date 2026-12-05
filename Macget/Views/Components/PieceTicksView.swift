import SwiftUI

/// Sixty-four hairline ticks under the hero: 4 pt empty, 6 pt landed, 10 pt
/// where a worker is writing. Active ticks pulse only while bytes move.
struct PieceTicksView: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    let ticks: [TickState]
    var isMoving = false

    var body: some View {
        let pulse = isMoving && motion.allowsLoop(.tickPulse) && ticks.contains(.active)
        Group {
            if pulse {
                TimelineView(.animation(minimumInterval: 1.0 / 20)) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9
                    row(activeOpacity: 0.55 + 0.45 * (0.5 + 0.5 * cos(t * 2 * .pi)))
                }
            } else {
                row(activeOpacity: 1)
            }
        }
        .frame(height: 10)
        .accessibilityHidden(true)
    }

    private func row(activeOpacity: Double) -> some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(ticks.enumerated()), id: \.offset) { _, tick in
                RoundedRectangle(cornerRadius: 1)
                    .fill(color(tick))
                    .frame(height: height(tick))
                    .opacity(tick == .active ? activeOpacity : 1)
            }
        }
        .frame(maxHeight: .infinity, alignment: .bottom)
        .animation(motion.reduceMotion ? nil : .easeOut(duration: 0.2), value: ticks)
    }

    private func height(_ t: TickState) -> CGFloat {
        switch t { case .empty: 4; case .landed: 6; case .active: 10 }
    }

    private func color(_ t: TickState) -> Color {
        switch t { case .empty: theme.stroke; case .landed: theme.ink2; case .active: theme.ink }
    }
}

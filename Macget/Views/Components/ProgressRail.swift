import SwiftUI

/// The progress rail: `ink2` to `ink` while running, `haze` when paused, a soft
/// sweep when indeterminate, `ok` when done. Only the hero shows the head ring,
/// and it glows only while bytes are moving.
struct ProgressRail: View {
    typealias State = RailState
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion

    let state: State
    var height: CGFloat = Theme.Size.heroRail
    var showsHead = false
    var isMoving = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let f = CGFloat(min(max(state.fraction, 0), 1))
            ZStack(alignment: .leading) {
                Capsule().fill(theme.stroke.opacity(0.8))
                switch state {
                case .running:
                    Capsule().fill(theme.railGradient).frame(width: max(height, w * f))
                case .paused:
                    Capsule().fill(theme.haze).frame(width: f > 0 ? max(height, w * f) : 0)
                case .done:
                    Capsule().fill(theme.ok)
                case .indeterminate:
                    IndeterminateSweep(color: theme.ink2, animate: motion.allowsLoop(.indeterminateSweep))
                        .clipShape(Capsule())
                }
                if showsHead, case .running = state {
                    head.offset(x: w * f - Theme.Size.railHead / 2)
                } else if showsHead, case .paused = state {
                    head.offset(x: w * f - Theme.Size.railHead / 2)
                }
            }
            .frame(height: height)
            .frame(maxHeight: .infinity)
            .animation(motion.railAnimation, value: f)
        }
        .frame(height: max(height, showsHead ? Theme.Size.railHead + 10 : height))
        .accessibilityHidden(true)
    }

    private var head: some View {
        let paused: Bool = { if case .paused = state { return true } else { return false } }()
        let ring = paused ? theme.haze : theme.ink
        let glow = !paused && isMoving && motion.allowsLoop(.railHeadGlow)
        return Circle()
            .fill(theme.raised)
            .overlay(Circle().strokeBorder(ring, lineWidth: 2))
            .frame(width: Theme.Size.railHead, height: Theme.Size.railHead)
            .background(Circle().fill(ring.opacity(glow ? 0.14 : 0)).frame(width: 22, height: 22))
    }
}

/// A 40%-wide soft band that sweeps across, or a static 40% fill under Reduce
/// Motion.
private struct IndeterminateSweep: View {
    let color: Color
    let animate: Bool

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            if animate {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                    band.frame(width: w * 0.4)
                        .offset(x: -w * 0.4 + t * w * 1.4)
                }
            } else {
                Rectangle().fill(color.opacity(0.4))
            }
        }
    }

    private var band: some View {
        LinearGradient(colors: [color.opacity(0), color, color.opacity(0)], startPoint: .leading, endPoint: .trailing)
    }
}

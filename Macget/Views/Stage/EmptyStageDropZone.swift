import SwiftUI

/// When nothing is running, the Stage becomes a drop zone, so the first screen
/// of a new install says what to do. The dashed edge brightens while something
/// is dragged over the window.
struct EmptyStageDropZone: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    var isTargeted = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        VStack(spacing: 0) {
            Image(systemName: "arrow.down")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(theme.muted)
            Text("Drop a link, file or torrent")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.text)
                .padding(.top, 8)
                .padding(.bottom, 2)
            Text("or paste anywhere in the window")
                .font(Theme.Typeface.body)
                .foregroundStyle(theme.muted)
        }
        .frame(maxWidth: .infinity)
        .padding(26)
        .background(shape.fill(theme.raised.opacity(isTargeted ? 0.75 : 0.5)))
        .overlay {
            if isTargeted && motion.allowsLoop(.dropBreathe) {
                PhaseAnimator([1.0, 0.55]) { o in
                    shape.strokeBorder(theme.ink.opacity(o), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                } animation: { _ in .easeInOut(duration: 0.7) }
            } else {
                shape.strokeBorder(isTargeted ? theme.ink : theme.ink2, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
            }
        }
        .animation(motion.animation(.dropZone), value: isTargeted)
        .accessibilityElement(children: .combine)
    }
}

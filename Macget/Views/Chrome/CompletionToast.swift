import SwiftUI

/// A small card in the window corner with the one action you want next.
/// Rises 8 pt and fades in; stays 6 s, longer while hovered.
struct CompletionToast: View {
    @Environment(\.theme) private var theme
    let toast: ToastCenter.Toast
    let center: ToastCenter

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.toast, style: .continuous)
        HStack(spacing: 12) {
            Image(systemName: "checkmark")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(theme.blueInk)
                .frame(width: 30, height: 30)
                .background(Circle().fill(theme.blueInk.opacity(0.14)))
            VStack(alignment: .leading, spacing: 1) {
                Text(toast.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.fg)
                Text(toast.subtitle).font(Theme.Typeface.small).foregroundStyle(theme.fg3)
            }
            .lineLimit(1)
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([toast.fileURL])
                center.dismiss()
            }
            .buttonStyle(.app(.secondary))
        }
        .padding(.vertical, 10)
        .padding(.leading, 10)
        .padding(.trailing, 12)
        .background(shape.fill(theme.sheet))
        .overlay(shape.strokeBorder(theme.hair))
        .shadow(color: theme.shadow, radius: 16, y: 12)
        .onHover { center.setHovering($0) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isStaticText)
    }
}

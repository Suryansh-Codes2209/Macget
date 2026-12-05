import SwiftUI

/// The Library's lenses: "All" plus one chip per kind, multi-select. Selecting
/// "All" clears the others. A group of toggles for VoiceOver.
struct LensBar: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    @Binding var selection: Set<LibraryLens>
    let counts: [LibraryLens: Int]
    let total: Int

    private var lenses: [LibraryLens] {
        LibraryLens.allCases.filter { $0 != .other || (counts[.other] ?? 0) > 0 }
    }

    var body: some View {
        HStack(spacing: 2) {
            chip("All", count: total, selected: selection.isEmpty) {
                withAnimation(motion.animation(.lensSelect)) { selection.removeAll() }
            }
            ForEach(lenses) { lens in
                chip(lens.displayName, count: counts[lens] ?? 0, selected: selection.contains(lens)) {
                    withAnimation(motion.animation(.lensSelect)) {
                        if selection.contains(lens) { selection.remove(lens) } else { selection.insert(lens) }
                    }
                }
            }
        }
        .padding(3)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.lens, style: .continuous)
                .fill(theme.surface.opacity(0.7))
                .overlay(alignment: .top) {
                    RoundedRectangle(cornerRadius: Theme.Radius.lens, style: .continuous).inset(by: 0.5)
                        .stroke(LinearGradient(colors: [theme.highlight, .clear], startPoint: .top,
                                               endPoint: .init(x: 0.5, y: 0.12)), lineWidth: 1)
                }
        }
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.lens, style: .continuous).strokeBorder(theme.stroke))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Library lenses")
    }

    private func chip(_ title: String, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text("\(count)").font(.system(size: 12, weight: .medium).monospacedDigit()).opacity(0.7)
            }
            .foregroundStyle(selected ? theme.text : theme.muted)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: Theme.Radius.lensChip, style: .continuous)
                        .fill(theme.raised)
                        .shadow(color: theme.shadow.opacity(0.8), radius: 2, y: 1.5)
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.lensChip, style: .continuous)
                            .strokeBorder(theme.stroke))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.lensChip))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(count)")
        .accessibilityAddTraits(selected ? [.isSelected, .isToggle] : [.isToggle])
    }
}

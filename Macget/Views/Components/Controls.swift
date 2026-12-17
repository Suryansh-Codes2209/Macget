import SwiftUI

// Small building blocks shared by the pages. Each one is a few lines of the
// mockup's CSS, kept in one place so the pages read as layout.

/// A rounded group of rows on a white sheet: the macOS "grouped" look.
struct GroupCard: ViewModifier {
    @Environment(\.theme) private var theme
    var radius: CGFloat = Theme.Radius.group

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(shape.fill(theme.sheet))
            .clipShape(shape)
            .overlay(shape.strokeBorder(theme.hair2, lineWidth: 1))
    }
}

extension View {
    func groupCard(radius: CGFloat = Theme.Radius.group) -> some View {
        modifier(GroupCard(radius: radius))
    }
}

/// A one-point rule between rows in a group.
struct RowDivider: View {
    @Environment(\.theme) private var theme
    var body: some View { Rectangle().fill(theme.rule).frame(height: 1) }
}

/// "Downloading 2" on the left, an optional note or link on the right.
struct SectionHeading<Trailing: View>: View {
    @Environment(\.theme) private var theme
    let title: String
    var count: Int?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(Text(title).foregroundStyle(theme.fg))\(Text(count.map { " \($0)" } ?? "").fontWeight(.regular).foregroundStyle(theme.fg3))")
                .font(Theme.Typeface.heading)
                .monospacedDigit()
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            trailing()
                .font(Theme.Typeface.small)
                .foregroundStyle(theme.fg3)
        }
        .padding(.horizontal, 2)
    }
}

extension SectionHeading where Trailing == EmptyView {
    init(title: String, count: Int? = nil) {
        self.init(title: title, count: count) { EmptyView() }
    }
}

/// A capsule progress bar: blue on the empty track. Indeterminate sweeps a
/// short segment (held still under Reduce Motion).
struct ProgressBar: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    let fraction: Double
    var height: CGFloat = Theme.Size.rowBar
    var indeterminate = false
    var color: Color?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(theme.cell)
                if indeterminate {
                    sweep(width: geo.size.width)
                } else {
                    Capsule().fill(color ?? theme.blueInk)
                        .frame(width: max(fraction > 0 ? height : 0, geo.size.width * min(1, max(0, fraction))))
                        .animation(motion.animation(.railWidth), value: fraction)
                }
            }
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue(indeterminate ? "In progress" : "\(Int(fraction * 100)) percent")
    }

    @ViewBuilder
    private func sweep(width: CGFloat) -> some View {
        let segment = width * 0.28
        if motion.allowsLoop(.indeterminateSweep) {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                let t = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                Capsule().fill((color ?? theme.blueInk).opacity(0.75))
                    .frame(width: segment)
                    .offset(x: (width + segment) * t - segment)
            }
            .clipShape(Capsule())
        } else {
            Capsule().fill((color ?? theme.blueInk).opacity(0.5)).frame(width: segment)
        }
    }
}

/// A status in words with its icon, in the status's ink. Never colour alone.
struct StatusLabel: View {
    @Environment(\.theme) private var theme
    let text: String
    let tone: StatusCopy.Tone

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: symbol)
        }
        .labelStyle(.titleAndIcon)
        .font(.system(size: 12.5, weight: .semibold))
        .foregroundStyle(color)
        .lineLimit(1)
        .fixedSize()
    }

    private var symbol: String {
        switch tone {
        case .waiting: return "clock"
        case .problem: return "exclamationmark.triangle"
        case .info:    return "info.circle"
        }
    }

    private var color: Color {
        switch tone {
        case .waiting: return theme.warn
        case .problem: return theme.alarm
        case .info:    return theme.blueInk
        }
    }
}

/// A keyboard shortcut hint, like ⌘L.
struct KeyHint: View {
    @Environment(\.theme) private var theme
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(theme.fg3)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(theme.sheet2))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(theme.hair))
            .accessibilityHidden(true)
    }
}

/// "› Details" / "⌄ Details": a chevron that turns, and the title.
struct DisclosureButton: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    let title: String
    @Binding var isExpanded: Bool
    var trailingChevron = false
    var weight: Font.Weight = .semibold

    var body: some View {
        Button {
            withAnimation(motion.animation(.heroExpand)) { isExpanded.toggle() }
        } label: {
            HStack(spacing: 5) {
                if !trailingChevron { chevron }
                Text(title).fontWeight(weight).monospacedDigit()
                if trailingChevron { chevron }
            }
            .font(.system(size: 12.5))
            .foregroundStyle(theme.fg2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 10, weight: .bold))
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
    }
}

/// A plain blue text link-button.
struct LinkButton: View {
    @Environment(\.theme) private var theme
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12.5)).foregroundStyle(theme.blueInk)
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
    }
}

import SwiftUI

/// "Now 3", "Up next 3", "Library" with optional trailing content.
struct SectionHeader<Trailing: View>: View {
    @Environment(\.theme) private var theme
    let title: String
    var count: Int?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(Theme.Typeface.section)
                .foregroundStyle(theme.text)
            if let count {
                Text("\(count)")
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(theme.muted)
                    .contentTransition(.numericText(value: Double(count)))
            }
            Spacer(minLength: 8)
            trailing()
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isHeader)
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(title: String, count: Int? = nil) {
        self.init(title: title, count: count, trailing: { EmptyView() })
    }
}

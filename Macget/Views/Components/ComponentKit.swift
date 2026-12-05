#if DEBUG
import SwiftUI

/// The mockup's "component kit" sheet, as a preview: every atom in its states,
/// for checking side by side against the HTML in Day and Night.
struct ComponentKit: View {
    @Environment(\.theme) private var theme

    var body: some View {
        let rows = PreviewFixtures.all()
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 8) {
                    ForEach([PillState.downloading, .done, .paused, .failed, .seeding, .waiting("Waiting"), .merging], id: \.label) {
                        StatusPill(state: $0)
                    }
                }
                HStack(spacing: 8) {
                    Button("Download") {}.buttonStyle(.moon(.primary))
                    Button("Show in Finder") {}.buttonStyle(.moon(.secondary))
                    Button("Cancel") {}.buttonStyle(.moon(.ghost))
                }
                HStack(spacing: 8) {
                    ForEach(Array(zip(FileGlyphKind.allCases, ["MKV", "ZIP", "DMG", "EPUB", "BT", "MP3"])), id: \.0) {
                        FileGlyph(kind: $0.0, label: $0.1)
                    }
                }
                VStack(spacing: 12) {
                    ProgressRail(state: .running(0.62), showsHead: true, isMoving: true)
                    ProgressRail(state: .paused(0.41), showsHead: true)
                    ProgressRail(state: .indeterminate)
                    ProgressRail(state: .done)
                    PieceTicksView(ticks: PieceTicks.reduce(segments: PreviewFixtures.inspection(for: PreviewFixtures.heroID, rows: rows)?.segments, fraction: 0.62), isMoving: true)
                }
                LinkSplitBar(links: [PreviewFixtures.wifi, PreviewFixtures.iphone])
                SectionHeader(title: "Now", count: 3)
            }
            .padding(26)
        }
        .background(theme.groundGradient)
        .overlay(GrainOverlay())
    }
}

#Preview("Kit, Day") {
    ComponentKit().frame(width: 620, height: 560).themedRoot().environment(\.colorScheme, .light)
}

#Preview("Kit, Night") {
    ComponentKit().frame(width: 620, height: 560).environment(\.colorScheme, .dark).themedRoot()
}
#endif

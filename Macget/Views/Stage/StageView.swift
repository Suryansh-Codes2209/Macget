import SwiftUI

/// "Now" and "Up next": the hero beside a column of compact cards (1.65 : 1),
/// one column under 980 pt, then the queued deck. When nothing is running or
/// queued, the drop zone.
struct StageView: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    let layout: StageShelfLayout
    let allRows: [DownloadRowItem]
    let inspector: InspectorModel
    let actions: DownloadActions
    let width: CGFloat
    @Binding var heroExpanded: Bool
    @Binding var deckExpanded: Bool
    @Binding var showAllActive: Bool
    var isDropTargeted = false
    @Namespace private var stageSpace

    private var singleColumn: Bool { width < Theme.Size.stageSingleColumnWidth }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if layout.stageIsEmpty {
                SectionHeader(title: "Now", count: 0).padding(.top, 10).padding(.bottom, 10)
                EmptyStageDropZone(isTargeted: isDropTargeted)
            } else {
                if let hero = layout.hero {
                    SectionHeader(title: "Now", count: 1 + layout.compact.count + layout.hiddenActiveCount) {
                        if layout.hiddenActiveCount > 0 || showAllActive {
                            Button(showAllActive ? "Show fewer" : "Show all \(1 + layout.compact.count + layout.hiddenActiveCount)") {
                                withAnimation(motion.animation(.cardEnter)) { showAllActive.toggle() }
                            }
                            .buttonStyle(.moon(.ghost, compact: true))
                        }
                    }
                    .padding(.top, 10)
                    .padding(.bottom, 10)
                    grid(hero)
                }
                if !layout.upNext.isEmpty {
                    SectionHeader(title: "Up next", count: layout.upNext.count) {
                        if deckExpanded {
                            Button("Done") { withAnimation(motion.animation(.deckLift)) { deckExpanded = false } }
                                .buttonStyle(.moon(.ghost, compact: true))
                        } else {
                            Text("Drag to reorder")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(theme.muted)
                        }
                    }
                    .padding(.top, layout.hero == nil ? 10 : Theme.Spacing.sectionGap + 10)
                    .padding(.bottom, 10)
                    UpNextDeck(rows: layout.upNext, order: allRows, actions: actions, isExpanded: $deckExpanded)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("stage")
    }

    @ViewBuilder
    private func grid(_ hero: DownloadRowItem) -> some View {
        let heroCard = HeroCard(
            row: hero,
            ticks: PieceTicks.reduce(segments: inspector.currentTarget == hero.id ? inspector.inspection?.segments : nil,
                                     fraction: hero.fractionComplete,
                                     count: Theme.Size.tickCount),
            actions: actions,
            isExpanded: $heroExpanded,
            detail: heroExpanded ? AnyView(DetailSections(model: inspector, row: hero, columns: singleColumn ? 1 : 2,
                                                          chooseFiles: actions.chooseFiles)) : nil
        )
        .id(hero.id)
        .transition(.opacity)

        if layout.compact.isEmpty || singleColumn || heroExpanded {
            VStack(spacing: Theme.Spacing.cardGap) {
                heroCard
                compactColumn(grid: !singleColumn && heroExpanded)
            }
        } else {
            HStack(alignment: .top, spacing: Theme.Spacing.cardGap) {
                heroCard
                    .frame(width: (width - Theme.Spacing.cardGap) * 1.65 / 2.65)
                    .frame(maxHeight: .infinity)
                compactColumn(grid: false)
                    .frame(maxWidth: .infinity)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Compact cards stack in one column beside the hero, or flow in two
    /// columns under an expanded hero.
    @ViewBuilder
    private func compactColumn(grid: Bool) -> some View {
        if grid {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: Theme.Spacing.cardGap),
                                GridItem(.flexible(), spacing: Theme.Spacing.cardGap)],
                      spacing: Theme.Spacing.cardGap) {
                ForEach(layout.compact) { CompactCard(row: $0, actions: actions).transition(.opacity) }
            }
        } else {
            VStack(spacing: Theme.Spacing.cardGap) {
                ForEach(layout.compact) { CompactCard(row: $0, actions: actions).transition(.opacity) }
            }
        }
    }
}

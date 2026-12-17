import SwiftUI

/// The selected download, opened up: big plain figures ("62% downloaded",
/// "41.6 MB/s speed", "About 1 min left"), a thick bar, Pause and ⋯, and a
/// Details disclosure (closed by default) with the piece map, the speed over
/// the last minute and, one step further, the connections.
struct HeroDownloadCard: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    let row: DownloadRowItem
    let inspector: InspectorModel
    let actions: DownloadActions
    @Binding var detailsExpanded: Bool
    @Binding var connectionsExpanded: Bool

    var body: some View {
        let f = DownloadFigures.make(row)
        VStack(alignment: .leading, spacing: 14) {
            header
            VStack(alignment: .leading, spacing: 12) {
                figures(f)
                ProgressBar(fraction: f.fraction, height: Theme.Size.heroBar, indeterminate: f.isIndeterminate)
            }
            details
        }
        .padding(.horizontal, Theme.Spacing.rowInset)
        .padding(.top, 16)
        .padding(.bottom, detailsExpanded ? 18 : 12)
        .contentShape(Rectangle())
        .contextMenu { DownloadMenuItems(rows: [row], actions: actions, includesDetails: false) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AccessibilityText.label(row))
    }

    private var header: some View {
        HStack(spacing: 14) {
            FileGlyph(row: row, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.filename)
                    .font(Theme.Typeface.heroName)
                    .tracking(-0.15)
                    .foregroundStyle(theme.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(DownloadFigures.source(row))
                    .font(Theme.Typeface.meta)
                    .foregroundStyle(theme.fg3)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            Button { actions.pause(row.id) } label: { Label("Pause", systemImage: "pause") }
                .buttonStyle(.app(.secondary))
            Menu {
                Button(detailsExpanded ? "Hide Details" : "Show Details") {
                    withAnimation(motion.animation(.heroExpand)) { detailsExpanded.toggle() }
                }
                DownloadMenuItems(rows: [row], actions: actions, includesDetails: false)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.fg2)
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous).fill(theme.sheet))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous).strokeBorder(theme.hair))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More actions")
        }
    }

    private func figures(_ f: DownloadFigures) -> some View {
        HStack(alignment: .bottom, spacing: 44) {
            if let percent = f.percent {
                figure(percent, "downloaded", font: Theme.Typeface.figureLarge)
                    .contentTransition(motion.reduceMotion ? .identity : .numericText(value: f.fraction))
                    .animation(motion.animation(.numeric), value: percent)
            }
            if let phase = f.phase {
                figure(phase, "right now", font: Theme.Typeface.figure)
            } else {
                figure(f.speed, "speed", font: Theme.Typeface.figure)
                if let left = f.left { figure(left, "left", font: Theme.Typeface.figure) }
            }
            Spacer(minLength: 0)
            Text(f.size)
                .font(Theme.Typeface.metaDigits)
                .foregroundStyle(theme.fg3)
                .padding(.bottom, 1)
                .lineLimit(1)
        }
    }

    private func figure(_ value: String, _ label: String, font: Font) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(font)
                .tracking(-0.4)
                .foregroundStyle(theme.fg)
                .lineLimit(1)
                .fixedSize()
            Text(label)
                .font(Theme.Typeface.small)
                .foregroundStyle(theme.fg3)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Details

    @ViewBuilder
    private var details: some View {
        if detailsExpanded {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    DisclosureButton(title: "Details", isExpanded: $detailsExpanded)
                    Spacer()
                    DisclosureButton(title: "\(connectionsExpanded ? "Hide" : "Show") connections (\(connectionCount))",
                                     isExpanded: $connectionsExpanded, trailingChevron: true, weight: .regular)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 32) {
                        pieceMap.fixedSize()
                        SpeedBarsView(series: inspector.selectedSeries)
                            .frame(minWidth: 160, maxWidth: .infinity)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        pieceMap
                        SpeedBarsView(series: inspector.selectedSeries)
                    }
                }
                if connectionsExpanded {
                    RowDivider().padding(.vertical, 2)
                    ConnectionDetails(inspection: inspection, row: row, chooseFiles: actions.chooseFiles)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 14)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.inner, style: .continuous).fill(theme.paper2))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.inner, style: .continuous).strokeBorder(theme.rule))
            .transition(.opacity)
        } else {
            DisclosureButton(title: "Details", isExpanded: $detailsExpanded)
                .help("Shows how the file is coming in")
        }
    }

    @ViewBuilder
    private var pieceMap: some View {
        if let segments = inspection?.segments, !segments.isEmpty {
            SegmentMapView(segments: segments, links: row.links)
        }
    }

    private var inspection: DownloadInspection? {
        inspector.currentTarget == row.id ? inspector.inspection : nil
    }

    private var connectionCount: Int {
        if let i = inspection, i.isLive { return i.activeWorkers }
        return row.threadCount
    }
}

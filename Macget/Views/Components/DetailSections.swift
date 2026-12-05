import SwiftUI
import AppKit

/// Everything the old inspector showed about one download, as sections that
/// the expanded hero lays out in two columns and the detail popover in one:
/// speed chart with the worker overlay, piece map, per-link chart and
/// breakdown, transfer and connection stats, torrent files and the source.
struct DetailSections: View {
    @Environment(\.theme) private var theme
    let model: InspectorModel
    let row: DownloadRowItem
    var columns = 2
    var chooseFiles: (DownloadRowItem) -> Void = { _ in }

    private struct Stat: Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    var body: some View {
        if columns == 2 {
            HStack(alignment: .top, spacing: 22) {
                VStack(alignment: .leading, spacing: 18) { activity }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                VStack(alignment: .leading, spacing: 18) { facts }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        } else {
            VStack(alignment: .leading, spacing: 18) {
                activity
                facts
            }
        }
    }

    // MARK: Activity (left column)

    @ViewBuilder
    private var activity: some View {
        SpeedChartView(
            series: model.selectedSeries,
            isLive: row.status == .downloading,
            height: 84,
            caption: nil,
            workers: model.inspection?.isLive == true ? model.workerSeries : nil,
            workerScale: model.inspection?.effectiveThreads ?? 1
        )

        if let inspection = model.inspection, !inspection.segments.isEmpty {
            section("Pieces", subtitle: piecesSubtitle(inspection)) {
                SegmentMapView(segments: inspection.segments, isLive: inspection.isLive)
            }
        }

        if row.links.count >= 2 {
            section("Network links", subtitle: row.links.contains(where: \.isEstimate) ? "estimated" : "\(row.links.count)") {
                VStack(alignment: .leading, spacing: 8) {
                    LinkSpeedChartView(series: model.linkSeries, links: row.links)
                    ForEach(Array(row.links.enumerated()), id: \.element.id) { index, link in
                        HStack(spacing: 6) {
                            Circle().fill(LinkPalette.color(at: index, theme: theme)).frame(width: 7, height: 7)
                            Text(link.displayName).lineLimit(1)
                            Spacer()
                            if link.status == .active {
                                Text(ByteFormatter.speedString(link.speedBytesPerSec)).monospacedDigit()
                            } else {
                                Text(LinkBreakdownText.statusText(link.status)).foregroundStyle(theme.muted)
                            }
                        }
                        .font(Theme.Typeface.meta)
                        .foregroundStyle(theme.text)
                        HStack {
                            Text(ByteCountFormatter.string(fromByteCount: link.bytesThisSession, countStyle: .file))
                            Text("·")
                            Text(row.isTorrent && link.activeConnections == 0 ? "— connections" : "\(link.activeConnections) connections")
                        }
                        .font(Theme.Typeface.small)
                        .foregroundStyle(theme.muted)
                        .padding(.leading, 13)
                    }
                }
            }
        }
    }

    // MARK: Facts (right column)

    @ViewBuilder
    private var facts: some View {
        section("Transfer") { statGrid(transferStats) }

        if let inspection = model.inspection {
            section("Connections", subtitle: inspection.isLive ? "\(inspection.activeWorkers) active" : nil) {
                statGrid(connectionStats(inspection))
            }
        }

        let notes = RowPresentation.make(row).notes
        if !notes.isEmpty {
            ForEach(notes, id: \.self) { note in
                Label(note, systemImage: "exclamationmark.circle")
                    .font(Theme.Typeface.meta)
                    .foregroundStyle(theme.muted)
            }
        }

        if row.isTorrent, let files = row.torrentFiles, !files.isEmpty {
            section("Files", subtitle: "\(files.count)") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(files.prefix(50)) { fileRow($0) }
                    if files.count > 50 {
                        Text("+\(files.count - 50) more").font(Theme.Typeface.meta).foregroundStyle(theme.muted)
                    }
                    if files.count > 1 {
                        Button("Choose Files…") { chooseFiles(row) }
                            .buttonStyle(.moon(.secondary, compact: true))
                            .padding(.top, 2)
                    }
                }
            }
        }

        section("Source") {
            VStack(alignment: .leading, spacing: 6) {
                detailRow("Host", row.url.host ?? row.url.absoluteString)
                detailRow("Saved to", row.destinationURL.deletingLastPathComponent().path)
            }
        }
    }

    private func fileRow(_ file: TorrentFileEntry) -> some View {
        let url = DownloadRowItem.resolve(file.path, under: row.destinationURL)
        let exists = FileManager.default.fileExists(atPath: url.path)
        return HStack(spacing: 8) {
            Text(file.displayName)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(file.selected ? theme.text : theme.muted)
            Spacer(minLength: 8)
            Text(ByteFormatter.string(file.length)).monospacedDigit().foregroundStyle(theme.muted)
            Button {
                NSWorkspace.shared.open(url)
            } label: {
                Image(systemName: "arrow.up.forward.app")
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.muted)
            .disabled(!exists)
            .help(exists ? "Open \(file.displayName)" : "Not downloaded")
        }
        .font(Theme.Typeface.meta)
    }

    private func piecesSubtitle(_ i: DownloadInspection) -> String? {
        guard let nominal = i.nominalSegmentBytes else { return nil }
        return "\(i.segments.count) × \(ByteFormatter.string(nominal))"
    }

    private var transferStats: [Stat] {
        var stats: [Stat] = [
            Stat(label: "Downloaded", value: ByteFormatter.string(row.bytesDownloaded)),
            Stat(label: "Total", value: ByteFormatter.string(row.totalBytes)),
            Stat(label: "Progress", value: String(format: "%.1f%%", row.fractionComplete * 100)),
        ]
        if let eta = row.etaSeconds, eta > 0 {
            stats.append(Stat(label: "Time left", value: ByteFormatter.etaString(eta)))
        }
        if row.isTorrent {
            stats.append(Stat(label: "Uploaded", value: ByteFormatter.string(row.uploadedBytes)))
            stats.append(Stat(label: "Upload", value: ByteFormatter.speedString(row.uploadSpeedBytesPerSec)))
            if let seeders = row.seeders { stats.append(Stat(label: "Seeders", value: "\(seeders)")) }
            if let peers = row.peers { stats.append(Stat(label: "Peers", value: "\(peers)")) }
        }
        return stats
    }

    private func connectionStats(_ i: DownloadInspection) -> [Stat] {
        var stats: [Stat] = []
        if i.isLive { stats.append(Stat(label: "Active now", value: "\(i.activeWorkers)")) }
        stats.append(Stat(label: "Effective", value: "\(i.effectiveThreads)"))
        stats.append(Stat(label: "Requested", value: "\(i.requestedThreads)"))
        if let cap = i.perHostCap { stats.append(Stat(label: "Host cap", value: "\(cap)")) }
        if let demoted = i.demotedTo { stats.append(Stat(label: "Demoted to", value: "\(demoted)")) }
        if i.isLive { stats.append(Stat(label: "Limited by", value: i.limitedBy.displayText)) }
        if i.splitCount > 0 { stats.append(Stat(label: "Endgame splits", value: "\(i.splitCount)")) }
        if !i.supportsRange { stats.append(Stat(label: "Range support", value: "No — single stream")) }
        return stats
    }

    // MARK: Building blocks

    private func section<Content: View>(_ title: String, subtitle: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.text)
                if let subtitle {
                    Text(subtitle)
                        .font(Theme.Typeface.small.monospacedDigit())
                        .foregroundStyle(theme.muted)
                }
                Spacer(minLength: 0)
            }
            content()
        }
    }

    private func statGrid(_ stats: [Stat]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
            ForEach(stats) { stat in
                GridRow {
                    Text(stat.label).foregroundStyle(theme.muted)
                    Spacer(minLength: 0)
                    Text(stat.value).monospacedDigit().foregroundStyle(theme.text)
                }
                .font(Theme.Typeface.meta)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(Theme.Typeface.small).foregroundStyle(theme.muted)
            Text(value)
                .font(Theme.Typeface.meta)
                .foregroundStyle(theme.text)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

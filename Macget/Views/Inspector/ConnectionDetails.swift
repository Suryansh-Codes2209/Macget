import SwiftUI
import AppKit

/// What "Show connections" reveals under a download's Details: which networks
/// carry it and how much, how many connections are open and what's limiting
/// them, a torrent's files, and where it comes from and goes to.
///
/// This is the secondary, more technical layer. The default surfaces say the
/// same things in plain words.
struct ConnectionDetails: View {
    @Environment(\.theme) private var theme
    let inspection: DownloadInspection?
    let row: DownloadRowItem
    var chooseFiles: (DownloadRowItem) -> Void = { _ in }

    private struct Stat: Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 32) {
            VStack(alignment: .leading, spacing: 16) {
                if row.links.count >= 2 { links }
                section("Connections") { statGrid(connectionStats) }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            VStack(alignment: .leading, spacing: 16) {
                if row.isTorrent, let files = row.torrentFiles, !files.isEmpty { torrentFiles(files) }
                section("Source") {
                    VStack(alignment: .leading, spacing: 6) {
                        detailRow("From", row.url.absoluteString)
                        detailRow("Saving to", row.destinationURL.deletingLastPathComponent().path)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    // MARK: Networks

    private var links: some View {
        section("Networks", subtitle: row.links.contains(where: \.isEstimate) ? "estimated" : nil) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(row.links) { link in
                    HStack(spacing: 8) {
                        Image(systemName: LinkPalette.symbol(for: link.kind))
                            .foregroundStyle(LinkPalette.color(for: link.kind, theme: theme))
                            .frame(width: 16)
                        Text(PlainLinks.longName(link.displayName)).foregroundStyle(theme.fg)
                        Spacer(minLength: 8)
                        if link.status == .active {
                            Text(ByteFormatter.speedString(link.speedBytesPerSec)).monospacedDigit().foregroundStyle(theme.fg)
                        } else {
                            Text(LinkBreakdownText.statusText(link.status)).foregroundStyle(theme.fg3)
                        }
                    }
                    .font(Theme.Typeface.meta)
                    Text("\(ByteFormatter.string(link.bytesThisSession)) so far · \(row.isTorrent && link.activeConnections == 0 ? "—" : "\(link.activeConnections)") connections")
                        .font(Theme.Typeface.small)
                        .foregroundStyle(theme.fg3)
                        .monospacedDigit()
                        .padding(.leading, 24)
                }
            }
        }
    }

    private var connectionStats: [Stat] {
        var stats: [Stat] = []
        if let i = inspection {
            if i.isLive { stats.append(Stat(label: "Open now", value: "\(i.activeWorkers)")) }
            stats.append(Stat(label: "Allowed", value: "\(i.effectiveThreads)"))
            stats.append(Stat(label: "You asked for", value: "\(i.requestedThreads)"))
            if i.isLive { stats.append(Stat(label: "Limited by", value: i.limitedBy.displayText)) }
            if let cap = i.perHostCap { stats.append(Stat(label: "Learned limit", value: "\(cap)")) }
            if let demoted = i.demotedTo { stats.append(Stat(label: "Cut back to", value: "\(demoted)")) }
            if let nominal = i.nominalSegmentBytes {
                stats.append(Stat(label: "Parts", value: "\(i.segments.count) × \(ByteFormatter.string(nominal))"))
            }
            if i.splitCount > 0 { stats.append(Stat(label: "Parts split to finish", value: "\(i.splitCount)")) }
            if !i.supportsRange { stats.append(Stat(label: "Resumable", value: "No — one connection only")) }
        } else {
            stats.append(Stat(label: "Connections", value: "\(row.threadCount)"))
        }
        if row.isTorrent {
            if let seeders = row.seeders { stats.append(Stat(label: "People sharing", value: "\(seeders)")) }
            if let peers = row.peers { stats.append(Stat(label: "Connected to", value: "\(peers)")) }
            stats.append(Stat(label: "Uploaded", value: ByteFormatter.string(row.uploadedBytes)))
        }
        return stats
    }

    // MARK: Torrent files

    private func torrentFiles(_ files: [TorrentFileEntry]) -> some View {
        section("Files", subtitle: "\(files.count)") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(files.prefix(50)) { fileRow($0) }
                if files.count > 50 {
                    Text("+\(files.count - 50) more").font(Theme.Typeface.small).foregroundStyle(theme.fg3)
                }
                if files.count > 1 {
                    Button("Choose Files…") { chooseFiles(row) }
                        .buttonStyle(.app(.secondary, small: true))
                        .padding(.top, 2)
                }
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
                .foregroundStyle(file.selected ? theme.fg : theme.fg3)
            Spacer(minLength: 8)
            Text(ByteFormatter.string(file.length)).monospacedDigit().foregroundStyle(theme.fg3)
            Button {
                NSWorkspace.shared.open(url)
            } label: {
                Image(systemName: "arrow.up.forward.app")
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.fg3)
            .disabled(!exists)
            .help(exists ? "Open \(file.displayName)" : "Not downloaded yet")
        }
        .font(Theme.Typeface.meta)
    }

    // MARK: Building blocks

    private func section<Content: View>(_ title: String, subtitle: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(theme.fg2)
                if let subtitle {
                    Text(subtitle).font(Theme.Typeface.caption.monospacedDigit()).foregroundStyle(theme.fg3)
                }
            }
            content()
        }
    }

    private func statGrid(_ stats: [Stat]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
            ForEach(stats) { stat in
                GridRow {
                    Text(stat.label).foregroundStyle(theme.fg3)
                    Text(stat.value).monospacedDigit().foregroundStyle(theme.fg)
                        .gridColumnAlignment(.trailing)
                }
                .font(Theme.Typeface.meta)
            }
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(Theme.Typeface.caption).foregroundStyle(theme.fg3)
            Text(value)
                .font(Theme.Typeface.meta)
                .foregroundStyle(theme.fg)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }
}

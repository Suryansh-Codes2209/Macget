import SwiftUI

/// One-time confirmation shown before MacGet's first torrent.
///
/// This is deliberately explicit about uploading. A download manager that
/// quietly starts serving data on the user's connection would be a surprise, and
/// the listening port is a real change to their machine's network posture.
struct TorrentSetupSheet: View {
    @Bindable var model: TorrentSetupModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .padding(18)
        .frame(width: 460)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.up.arrow.down.circle.fill")
                .font(.system(size: 24))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("Turn on torrent support")
                    .font(.headline)
                Text("BitTorrent downloads and uploads at the same time")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            bullet(
                "arrow.up.circle",
                "You'll upload too.",
                "BitTorrent shares pieces with other peers while you download, and keeps seeding afterwards. You can cap the upload rate and how long it seeds in Settings › Torrents."
            )
            bullet(
                "network",
                "A listening port opens.",
                "MacGet listens on port 6881 by default so peers can reach you. Your IP address is visible to others in the same swarm — that's how BitTorrent works."
            )
            bullet(
                "checkmark.shield",
                "You're responsible for what you transfer.",
                "MacGet doesn't index or search for torrents. Only download material you have the right to."
            )
        }
    }

    private func bullet(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon)
                .foregroundStyle(.tint)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button("Cancel") { model.cancel() }
                .buttonStyle(.app(.ghost))
                .keyboardShortcut(.cancelAction)
            Button("Enable Torrents") { model.confirm() }
                .buttonStyle(.app(.primary))
                .keyboardShortcut(.defaultAction)
        }
    }
}

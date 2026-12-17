import SwiftUI

/// The Downloads page: what's downloading (the selected one opened up), what
/// you paused, what's up next, and the last couple that finished. With nothing
/// to do it is a quiet drop zone.
struct DownloadsPage: View {
    @Environment(\.theme) private var theme
    let layout: DownloadsLayout
    let allRows: [DownloadRowItem]
    let inspector: InspectorModel
    let actions: DownloadActions
    let selectedID: UUID?
    @Binding var detailsExpanded: Bool
    @Binding var connectionsExpanded: Bool
    let canStartNow: Bool
    let copiedLink: CopiedLinkModel
    let isDropTargeted: Bool
    let showFinished: () -> Void
    let showNeedsALook: () -> Void
    let browseBooks: () -> Void
    let addCopiedLink: (URL) -> Void

    var body: some View {
        if layout.hasNothingToDo && layout.recentlyFinished.isEmpty {
            EmptyDownloadsView(copiedLink: copiedLink, knownURLs: Set(allRows.map(\.url)),
                               isDropTargeted: isDropTargeted, browseBooks: browseBooks, add: addCopiedLink)
                .padding(Theme.Spacing.page)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !layout.needsALook.isEmpty {
                        needsALookNotice.padding(.bottom, Theme.Spacing.sectionGap - 6)
                    }
                    if layout.hasNothingToDo {
                        EmptyDownloadsView(copiedLink: copiedLink, knownURLs: Set(allRows.map(\.url)),
                                           isDropTargeted: isDropTargeted, browseBooks: browseBooks,
                                           add: addCopiedLink)
                            .frame(height: 380)
                            .padding(.bottom, Theme.Spacing.sectionGap)
                    }
                    downloading
                    paused
                    upNext
                    recentlyFinished
                }
                .padding(.horizontal, Theme.Spacing.page)
                .padding(.top, 20)
                .padding(.bottom, Theme.Spacing.page)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
        }
    }

    @ViewBuilder
    private var downloading: some View {
        if let hero = layout.hero(selected: selectedID) {
            section {
                SectionHeading(title: "Downloading", count: layout.downloading.count)
            } content: {
                VStack(spacing: 0) {
                    HeroDownloadCard(row: hero, inspector: inspector, actions: actions,
                                     detailsExpanded: $detailsExpanded, connectionsExpanded: $connectionsExpanded)
                        .id(hero.id)
                    ForEach(layout.others(selected: selectedID)) { row in
                        RowDivider()
                        ActiveRow(row: row, actions: actions)
                    }
                }
                .groupCard()
            }
        }
    }

    @ViewBuilder
    private var paused: some View {
        if !layout.paused.isEmpty {
            section {
                SectionHeading(title: "Paused", count: layout.paused.count) { Text("Picks up where it stopped") }
            } content: {
                RowGroup(items: layout.paused) { PausedRow(row: $0, actions: actions) }
            }
        }
    }

    @ViewBuilder
    private var upNext: some View {
        if !layout.upNext.isEmpty {
            section {
                SectionHeading(title: "Up next", count: layout.upNext.count) {
                    Text("Starts on its own when a download finishes")
                }
            } content: {
                RowGroup(items: layout.upNext) {
                    UpNextRow(row: $0, order: allRows, actions: actions, canStartNow: canStartNow)
                }
            }
        }
    }

    @ViewBuilder
    private var recentlyFinished: some View {
        if !layout.recentlyFinished.isEmpty {
            section {
                SectionHeading(title: "Recently finished") {
                    LinkButton("Show all \(layout.finished.count)", action: showFinished)
                }
            } content: {
                RowGroup(items: layout.recentlyFinished) { FinishedRow(row: $0, actions: actions) }
            }
        }
    }

    private var needsALookNotice: some View {
        let count = layout.needsALook.count
        return HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(theme.alarm)
            Text(count == 1 ? "1 download needs a look" : "\(count) downloads need a look")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.fg)
            Text("Nothing you’ve downloaded is lost.")
                .font(Theme.Typeface.meta)
                .foregroundStyle(theme.fg3)
            Spacer(minLength: 8)
            Button("Show", action: showNeedsALook).buttonStyle(.app(.secondary, small: true))
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .frame(minHeight: 44)
        .groupCard()
        .accessibilityElement(children: .combine)
    }

    /// A heading, its group, and the gap before the next section.
    private func section<Heading: View, Content: View>(@ViewBuilder heading: () -> Heading,
                                                       @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.headingGap) {
            heading()
            content()
        }
        .padding(.bottom, Theme.Spacing.sectionGap)
    }
}

/// "Paste or drop a link to start": a dashed drop zone with the logo, the
/// link you just copied (if any) ready to download, and a way into the free
/// books for anyone with nothing to download yet.
struct EmptyDownloadsView: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    let copiedLink: CopiedLinkModel
    let knownURLs: Set<URL>
    let isDropTargeted: Bool
    let browseBooks: () -> Void
    let add: (URL) -> Void

    var body: some View {
        VStack(spacing: 22) {
            MacGetLogo(size: 72)
            VStack(spacing: 8) {
                Text("Paste or drop a link to start")
                    .font(.system(size: 26, weight: .semibold))
                    .tracking(-0.5)
                    .foregroundStyle(theme.fg)
                    .multilineTextAlignment(.center)
                Text("Files, videos and torrents all work. You can quit anytime, and your downloads pick up where they left off.")
                    .font(.system(size: 14))
                    .lineSpacing(3)
                    .foregroundStyle(theme.fg2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            if let url = copiedLink.url, let name = copiedLink.displayName {
                copiedCard(url: url, name: name)
                    .transition(.opacity)
            }
            HStack(spacing: 10) {
                Text("Nothing to download yet?").foregroundStyle(theme.fg3)
                Button(action: browseBooks) { Label("Browse free books", systemImage: "book.closed") }
                    .buttonStyle(.app(.secondary))
            }
            .font(Theme.Typeface.body)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isDropTargeted ? theme.blueInk : theme.hair,
                              style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isDropTargeted ? theme.tint : .clear))
        }
        .animation(motion.animation(.dropZone), value: isDropTargeted)
        .animation(motion.animation(.cardEnter), value: copiedLink.url)
        .task {
            while !Task.isCancelled {
                copiedLink.refresh(known: knownURLs)
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Drop a link here to download it")
    }

    private func copiedCard(url: URL, name: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 17))
                .foregroundStyle(theme.blueInk)
            VStack(alignment: .leading, spacing: 2) {
                Text("You copied a link").font(Theme.Typeface.small).foregroundStyle(theme.fg3)
                Text(name).font(.system(size: 13, weight: .medium)).foregroundStyle(theme.fg)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button {
                add(url)
                copiedLink.dismiss()
            } label: {
                Label("Download", systemImage: "arrow.down.to.line")
            }
            .buttonStyle(.app(.primary))
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .frame(width: 480)
        .groupCard()
    }
}

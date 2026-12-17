import SwiftUI

/// Everything that finished, grouped Today / Yesterday / Earlier, with a
/// simple kind filter and a search field.
struct FinishedPage: View {
    @Environment(\.theme) private var theme
    let finished: [DownloadRowItem]
    let actions: DownloadActions
    @Binding var filters: Set<LibraryLens>
    @Binding var search: String
    let clearList: () -> Void

    var body: some View {
        let groups = DownloadsLayout.finishedGroups(finished, filters: filters, search: search,
                                                    now: Date(), calendar: .current)
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.sectionGap) {
                filterBar
                if finished.isEmpty {
                    emptyNote("Nothing has finished yet", "Downloads land here when they’re done.")
                } else if groups.isEmpty {
                    emptyNote("No matches", "Try a different word, or show all kinds.")
                } else {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: Theme.Spacing.headingGap) {
                            SectionHeading(title: group.title, count: group.rows.count)
                            RowGroup(items: group.rows) { FinishedRow(row: $0, actions: actions, showsReveal: true) }
                        }
                    }
                }
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, 20)
            .padding(.bottom, Theme.Spacing.page)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
    }

    private var filterBar: some View {
        let counts = DownloadsLayout.filterCounts(finished)
        let kinds = LibraryLens.allCases.filter { (counts[$0] ?? 0) > 0 }
        return HStack(spacing: 12) {
            HStack(spacing: 2) {
                chip("All", count: finished.count, selected: filters.isEmpty) { filters.removeAll() }
                ForEach(kinds) { kind in
                    chip(kind.displayName, count: counts[kind] ?? 0, selected: filters.contains(kind)) {
                        // One kind at a time reads as a simple segmented
                        // control; ⌘-click adds a second.
                        if NSEvent.modifierFlags.contains(.command) {
                            if filters.contains(kind) { filters.remove(kind) } else { filters.insert(kind) }
                        } else {
                            filters = filters == [kind] ? [] : [kind]
                        }
                    }
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.sheet2))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(theme.hair2))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Show")

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(theme.fg3)
                TextField("", text: $search, prompt: Text("Search finished").foregroundStyle(theme.fg3))
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Search finished downloads")
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.fg3)
                        .accessibilityLabel("Clear search")
                }
            }
            .font(Theme.Typeface.body)
            .padding(.horizontal, 9)
            .frame(width: 220, height: 28)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous).fill(theme.sheet))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous).strokeBorder(theme.hair))

            if !finished.isEmpty {
                Menu {
                    Button("Clear Finished from List", action: clearList)
                } label: {
                    Image(systemName: "ellipsis").frame(width: 28, height: 28)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .foregroundStyle(theme.fg2)
                .fixedSize()
                .help("More")
                .accessibilityLabel("More")
            }
        }
    }

    private func chip(_ title: String, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                Text("\(count)").font(.system(size: 12).monospacedDigit()).foregroundStyle(theme.fg3)
            }
            .foregroundStyle(selected ? theme.fg : theme.fg2)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(theme.sheet)
                        .shadow(color: theme.shadow, radius: 1, y: 0.5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(count)")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func emptyNote(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "checkmark.circle").font(.system(size: 28)).foregroundStyle(theme.fg3)
            Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(theme.fg)
            Text(detail).font(Theme.Typeface.body).foregroundStyle(theme.fg3)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }
}

/// Downloads that need you, each saying what happened, what MacGet is doing
/// and what you can do, with one main and one secondary button. The raw error
/// sits behind "Technical details".
struct NeedsLookPage: View {
    @Environment(\.theme) private var theme
    let items: [NeedsLookItem]
    let forgotten: Set<UUID>
    let perform: (StatusCopy.Action, NeedsLookItem) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.headingGap) {
                if items.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "checkmark.circle").font(.system(size: 28)).foregroundStyle(theme.fg3)
                        Text("Nothing needs a look").font(.system(size: 15, weight: .semibold)).foregroundStyle(theme.fg)
                        Text("Everything is downloading as it should.").font(Theme.Typeface.body).foregroundStyle(theme.fg3)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
                } else {
                    SectionHeading(title: "Needs a look", count: items.count) { Text(StatusCopy.pageNote) }
                    RowGroup(items: items) { item in
                        NeedsLookRow(item: item, forgotten: forgotten.contains(item.id), perform: perform)
                    }
                }
            }
            .frame(maxWidth: 820, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, 20)
            .padding(.bottom, Theme.Spacing.page)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
    }
}

struct NeedsLookRow: View {
    @Environment(\.theme) private var theme
    let item: NeedsLookItem
    let forgotten: Bool
    let perform: (StatusCopy.Action, NeedsLookItem) -> Void
    @State private var showsDetail = false

    var body: some View {
        let copy = StatusCopy.make(item)
        HStack(alignment: .top, spacing: 14) {
            FileGlyph(row: item.row, size: 40)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Text(item.row.filename)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.fg)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    StatusLabel(text: copy.status, tone: copy.tone)
                }
                Text(copy.message)
                    .font(Theme.Typeface.body)
                    .lineSpacing(3)
                    .foregroundStyle(theme.fg2)
                    .frame(maxWidth: 500, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    if forgotten {
                        Text("Forgotten. MacGet will try full speed the next time this download starts.")
                            .font(.system(size: 12.5, weight: .medium)).foregroundStyle(theme.fg)
                    } else if let doing = copy.doing {
                        Text(doing).font(.system(size: 12.5, weight: .medium).monospacedDigit()).foregroundStyle(theme.fg)
                    }
                    if copy.detail != nil {
                        DisclosureButton(title: "Technical details", isExpanded: $showsDetail, weight: .regular)
                    }
                    Spacer(minLength: 8)
                    if let secondary = copy.secondary {
                        Button(StatusCopy.title(secondary, for: copy)) { perform(secondary, item) }
                            .buttonStyle(.app(.secondary))
                    }
                    if let primary = copy.primary, !(primary == .forgetLimit && forgotten) {
                        Button(StatusCopy.title(primary, for: copy)) { perform(primary, item) }
                            .buttonStyle(.app(.primary))
                            .help(primary == .forgetLimit
                                  ? "MacGet learned to use fewer connections with this website. Forget that and try full speed."
                                  : "")
                    }
                }
                .padding(.top, 6)
                if showsDetail, let detail = copy.detail {
                    Text(detail)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(theme.fg3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.rowInset)
        .padding(.vertical, 18)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(item.row.filename), \(copy.status)")
    }
}

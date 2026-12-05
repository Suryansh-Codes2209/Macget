import SwiftUI

/// The Library: header with lenses, search and the "⋯" menu, then one card of
/// day-grouped rows. Click selects, ⌘-click and ⇧-click extend, ⌫ removes from
/// the list and ⌘⌫ removes and deletes the file. Double-click opens.
struct LibraryView: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    let layout: StageShelfLayout
    let actions: DownloadActions
    @Binding var lenses: Set<LibraryLens>
    @Binding var search: String
    @Binding var selection: Set<UUID>
    var clearCompleted: () -> Void = {}
    @State private var anchor: UUID?
    @FocusState private var focused: Bool

    private var flatRows: [DownloadRowItem] { layout.library.flatMap(\.rows) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            content
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library")
    }

    private var header: some View {
        SectionHeader(title: "Library") {
            HStack(spacing: 10) {
                LensBar(selection: $lenses, counts: layout.lensCounts, total: layout.libraryCount)
                searchField
                Menu {
                    Button("Clear Completed", action: clearCompleted)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.moon(.ghost, compact: true))
                .fixedSize()
                .help("Library options")
            }
        }
        .padding(.top, 12)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium))
            TextField("Search", text: $search)
                .textFieldStyle(.plain)
                .font(Theme.Typeface.meta)
                .foregroundStyle(theme.text)
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
            }
        }
        .foregroundStyle(theme.muted)
        .padding(.horizontal, 10)
        .frame(width: 170, height: 30)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous).fill(theme.surface.opacity(0.7)))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous).strokeBorder(theme.stroke))
    }

    @ViewBuilder
    private var content: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if layout.library.isEmpty {
                Text(layout.libraryCount == 0 ? "Finished downloads land here."
                                              : (search.isEmpty ? "Nothing matches these lenses" : "Nothing matches “\(search)”"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(theme.muted)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 8)
            }
            ForEach(layout.library) { day in
                Text(day.title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(theme.muted)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
                    .accessibilityAddTraits(.isHeader)
                ForEach(day.rows) { row in
                    LibraryRow(row: row, isSelected: selection.contains(row.id), actions: actions)
                        .gesture(TapGesture(count: 2).onEnded { open(row) })
                        .simultaneousGesture(TapGesture().modifiers(.command).onEnded { toggle(row) })
                        .simultaneousGesture(TapGesture().modifiers(.shift).onEnded { extend(to: row) })
                        .simultaneousGesture(TapGesture().onEnded { select(row) })
                        .contextMenu { DownloadMenuItems(rows: menuRows(for: row), actions: actions) }
                        .detailPopover(for: row, chooseFiles: actions.chooseFiles)
                        .transition(.opacity)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .padding(.bottom, 4)
        .moonCard()
        .animation(motion.animation(.libraryReflow), value: flatRows.map(\.id))
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(keys: [.delete, .deleteForward]) { press in
            guard !selection.isEmpty else { return .ignored }
            let delete = press.modifiers.contains(.command)
            selection.forEach { actions.remove($0, delete) }
            selection.removeAll()
            return .handled
        }
    }

    private func menuRows(for row: DownloadRowItem) -> [DownloadRowItem] {
        selection.contains(row.id) ? flatRows.filter { selection.contains($0.id) } : [row]
    }

    private func select(_ row: DownloadRowItem) {
        let mods = NSEvent.modifierFlags
        guard !mods.contains(.command), !mods.contains(.shift) else { return }
        selection = [row.id]
        anchor = row.id
        focused = true
    }

    private func toggle(_ row: DownloadRowItem) {
        if selection.contains(row.id) { selection.remove(row.id) } else { selection.insert(row.id) }
        anchor = row.id
        focused = true
    }

    private func extend(to row: DownloadRowItem) {
        let rows = flatRows
        guard let a = anchor.flatMap({ id in rows.firstIndex { $0.id == id } }),
              let b = rows.firstIndex(where: { $0.id == row.id }) else { select(row); return }
        selection = Set(rows[min(a, b)...max(a, b)].map(\.id))
        focused = true
    }

    private func open(_ row: DownloadRowItem) {
        if row.status == .completed { actions.open(row) } else { actions.showDetails(row) }
    }
}

import SwiftUI

extension Notification.Name {
    /// ⌘L: focus the add field.
    static let focusCommandBar = Notification.Name("Macget.focusCommandBar")
    /// Paste with no text field focused: fill the add field.
    static let pasteIntoCommandBar = Notification.Name("Macget.pasteIntoCommandBar")
}

/// The toolbar's one field: "Paste a link to download, or search". A pasted
/// link opens the add panel underneath (what it is, where it goes, Download);
/// plain text searches the free book libraries on Return. ⌘L focuses it and
/// ⌘N opens the panel empty.
struct CommandBar: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    @Bindable var model: CommandBarModel
    let addOptions: AddDownloadViewModel
    /// "Wi-Fi + iPhone together", for the panel's "Download using" row.
    let downloadUsing: String
    let searchBooks: (String) -> Void
    @FocusState private var focused: Bool

    private var isLink: Bool { model.addableURL != nil }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous)
        HStack(spacing: 8) {
            Image(systemName: isLink ? "link" : "plus")
                .font(.system(size: 13, weight: isLink ? .regular : .semibold))
                .foregroundStyle(theme.blueInk)
                .frame(width: 15)
            TextField("", text: $model.text,
                      prompt: Text("Paste a link to download, or search").foregroundStyle(theme.fg3))
                .textFieldStyle(.plain)
                .font(Theme.Typeface.body)
                .foregroundStyle(theme.fg)
                .focused($focused)
                .onChange(of: model.text) { _, _ in model.textChanged() }
                .onSubmit(submit)
                .onExitCommand { model.clear(); model.isExpanded = false }
                .accessibilityLabel("Paste a link to download, or search")
            trailing
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(width: Theme.Size.commandWidth, height: Theme.Size.commandHeight)
        .background(shape.fill(theme.sheet))
        .overlay(shape.strokeBorder(isLink ? theme.blueInk : theme.hair, lineWidth: isLink ? 1.5 : 1))
        .background {
            if isLink { shape.stroke(theme.blueInk.opacity(0.2), lineWidth: 6) }
        }
        .contentShape(shape)
        .onTapGesture { focused = true }
        .popover(isPresented: $model.isExpanded, arrowEdge: .bottom) {
            AddLinkPanel(model: model, vm: addOptions, downloadUsing: downloadUsing)
                .themedRoot()
        }
        .onChange(of: model.phase) { _, phase in
            switch phase {
            case .detected, .unreachable: model.isExpanded = true
            case .idle, .detecting: break
            case .searching: model.isExpanded = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusCommandBar)) { _ in focused = true }
        .onReceive(NotificationCenter.default.publisher(for: .openAddDownload)) { _ in
            model.isExpanded = true
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("commandBar")
    }

    @ViewBuilder
    private var trailing: some View {
        switch model.phase {
        case .idle:
            KeyHint(text: "⌘L")
        case .searching:
            Text("↩ Search free books")
                .font(Theme.Typeface.small).foregroundStyle(theme.fg3).lineLimit(1).fixedSize()
        case .detecting:
            ProgressView().controlSize(.mini)
        case .detected, .unreachable:
            EmptyView()
        }
    }

    private func submit() {
        if isLink {
            model.isExpanded = true
        } else if !model.searchQuery.isEmpty {
            searchBooks(model.searchQuery)
            model.clear()
        }
    }
}

/// What a pasted link is, where it will go and how, with Download and Add to
/// Up next. Empty (from ⌘N) it takes a link and lists what else can be pasted.
struct AddLinkPanel: View {
    @Environment(\.theme) private var theme
    @Bindable var model: CommandBarModel
    @Bindable var vm: AddDownloadViewModel
    let downloadUsing: String
    @State private var moreOptions = false

    private var url: URL? { model.addableURL }

    private var detection: LinkDetection? {
        if case .detected(_, let d) = model.phase { return d }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let url {
                header(url)
                RowDivider()
                options
                footer
            } else {
                pasteField
                RowDivider()
                alsoPaste
            }
        }
        .frame(width: 520)
        .background(theme.sheet)
        .onAppear { if let url { vm.urlString = url.absoluteString } }
        .onChange(of: model.text) { _, _ in if let url { vm.urlString = url.absoluteString } }
    }

    // MARK: Link

    private func header(_ url: URL) -> some View {
        HStack(spacing: 14) {
            FileGlyph(label: glyphLabel(url), size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(name(url))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.fg)
                    .lineLimit(1).truncationMode(.middle)
                Text(subtitle(url))
                    .font(Theme.Typeface.metaDigits)
                    .foregroundStyle(theme.fg3)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
    }

    private var options: some View {
        VStack(spacing: 0) {
            optionRow("Save to") {
                Label {
                    Text(vm.destinationFolder.lastPathComponent).foregroundStyle(theme.fg)
                } icon: {
                    Image(systemName: "folder").foregroundStyle(theme.blueInk)
                }
                .labelStyle(.titleAndIcon)
                Spacer(minLength: 8)
                Button("Change…") { vm.chooseFolder() }.buttonStyle(.app(.secondary))
            }
            RowDivider()
            optionRow("Download using") {
                Text(downloadUsing).foregroundStyle(theme.fg)
                Spacer(minLength: 0)
            }
            RowDivider()
            DisclosureButton(title: "More options", isExpanded: $moreOptions, weight: .regular)
                .font(Theme.Typeface.body)
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            if moreOptions {
                optionRow("Parts at once") {
                    Stepper(value: $vm.threadCount, in: 1...Download.maxThreadCount) {
                        Text("\(vm.threadCount)").monospacedDigit().foregroundStyle(theme.fg)
                    }
                    .help("How many pieces MacGet downloads at the same time. More is usually faster.")
                    Spacer(minLength: 0)
                }
                RowDivider()
                optionRow("Check file") {
                    TextField("Optional, e.g. sha256=…", text: $vm.checksumText)
                        .textFieldStyle(.roundedBorder)
                        .foregroundStyle(vm.checksumIsAcceptable ? theme.fg : theme.alarm)
                        .help("Paste the checksum the website lists, and MacGet confirms the file is intact.")
                }
                .padding(.bottom, 6)
            }
        }
        .font(Theme.Typeface.body)
        .padding(.horizontal, 18)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text(detection?.resumable == false
                 ? "This website can’t pick up where it left off, so keep MacGet open."
                 : "You can quit anytime. It picks up where it left off.")
                .font(Theme.Typeface.meta)
                .foregroundStyle(theme.fg3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Add to Up next") { submit(startNow: false) }
                .buttonStyle(.app(.secondary))
                .disabled(!vm.isValid || !vm.checksumIsAcceptable)
            Button { submit(startNow: true) } label: {
                Label("Download", systemImage: "arrow.down.to.line")
            }
            .buttonStyle(.app(.primary))
            .keyboardShortcut(.defaultAction)
            .disabled(!vm.isValid || !vm.checksumIsAcceptable)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(theme.sheet2)
        .overlay(alignment: .top) { RowDivider() }
    }

    // MARK: Empty

    private var pasteField: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Download a file").font(.system(size: 15, weight: .semibold)).foregroundStyle(theme.fg)
            TextField("Paste a link here", text: $model.text)
                .textFieldStyle(.roundedBorder)
                .onChange(of: model.text) { _, _ in model.textChanged() }
        }
        .padding(18)
    }

    private var alsoPaste: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("You can also paste")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(theme.fg2)
                .padding(.bottom, 6)
            also("play.rectangle", "A video page", "to save the video", first: true)
            also("link", "A torrent or magnet link", "to download the torrent")
            also("magnifyingglass", "A book title", "to search free libraries")
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 6)
    }

    private func also(_ symbol: String, _ title: String, _ rest: String, first: Bool = false) -> some View {
        VStack(spacing: 0) {
            if !first { RowDivider() }
            HStack(spacing: 10) {
                Image(systemName: symbol).foregroundStyle(theme.fg3).frame(width: 16)
                Text(title).fontWeight(.medium).foregroundStyle(theme.fg)
                Text(rest).foregroundStyle(theme.fg3)
                Spacer(minLength: 0)
            }
            .font(Theme.Typeface.body)
            .frame(minHeight: 36)
        }
    }

    // MARK: Helpers

    private func optionRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(label).foregroundStyle(theme.fg3).frame(width: 110, alignment: .leading)
            content()
        }
        .frame(minHeight: 44)
    }

    private func name(_ url: URL) -> String {
        if url.scheme?.lowercased() == "magnet" { return "Torrent (magnet link)" }
        let last = url.lastPathComponent
        return last.isEmpty || last == "/" ? (url.host ?? url.absoluteString) : last
    }

    private func glyphLabel(_ url: URL) -> String {
        if let d = detection {
            if d.typeLabel == "Torrent" { return "BT" }
            if d.typeLabel == "Video" { return "VID" }
        }
        let ext = url.pathExtension.uppercased()
        return ext.isEmpty ? "FILE" : String(ext.prefix(4))
    }

    private func subtitle(_ url: URL) -> String {
        let host = url.host.map { "from \($0)" }
        switch model.phase {
        case .detecting:
            return "Checking the link…"
        case .unreachable:
            return "Couldn’t check this link. You can still try downloading it."
        case .detected(_, let d):
            if d.typeLabel == "Video" { return ["Video", host].compactMap { $0 }.joined(separator: " · ") + " · you’ll pick the quality next" }
            if d.typeLabel == "Torrent" { return "Torrent · shares while it downloads" }
            return [d.sizeText, host].compactMap { $0 }.joined(separator: " · ")
        default:
            return host ?? ""
        }
    }

    private func submit(startNow: Bool) {
        vm.startImmediately = startNow
        Task {
            if await vm.submit() {
                vm.reset()
                model.clear()
                model.isExpanded = false
            }
        }
    }
}

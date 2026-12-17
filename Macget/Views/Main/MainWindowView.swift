import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The one window: a sidebar (Downloads, Finished, Needs a look, Free books)
/// and the selected page, with the add field, the connections button and
/// Pause all in a standard toolbar.
///
/// The brand is an accent here, not a costume: paper grounds, hairlines and
/// one blue on an otherwise native, plain-spoken window.
struct MainWindowView: View {
    @Bindable var listVM: DownloadListViewModel
    let appEnvironment: AppEnvironment
    @Bindable var mediaPick: MediaPickModel
    @Bindable var authPrompt: AuthPromptModel
    let inspector: InspectorModel
    /// The app's one settings model; the connections popover writes through it.
    let settingsVM: SettingsViewModel
    let connections: ConnectionsModel
    let hostLimits: HostLimitWatcher

    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    @Environment(\.openSettings) private var openSettings

    @State private var commandBar: CommandBarModel
    @State private var addOptions: AddDownloadViewModel
    @State private var toasts: ToastCenter
    @State private var copiedLink = CopiedLinkModel()

    @State private var page: SidebarPage = DemoMode.page ?? .downloads
    @State private var selectedID: UUID?
    @State private var detailsExpanded = DemoMode.detailsOpen
    @State private var connectionsExpanded = false
    @State private var showingConnections = false
    @State private var finishedFilters: Set<LibraryLens> = []
    @State private var finishedSearch = ""
    @State private var isDropTargeted = false
    @State private var bookModel: BookBrowserModel?
    @State private var filePickerRow: DownloadRowItem?
    @State private var pasteMonitor: Any?

    init(listVM: DownloadListViewModel, appEnvironment: AppEnvironment, mediaPick: MediaPickModel,
         authPrompt: AuthPromptModel, inspector: InspectorModel, settingsVM: SettingsViewModel,
         connections: ConnectionsModel, hostLimits: HostLimitWatcher) {
        self.listVM = listVM
        self.appEnvironment = appEnvironment
        self.mediaPick = mediaPick
        self.authPrompt = authPrompt
        self.inspector = inspector
        self.settingsVM = settingsVM
        self.connections = connections
        self.hostLimits = hostLimits
        _commandBar = State(initialValue: DemoMode.commandBar(defaultThreads: { [settingsVM] in settingsVM.settings.defaultThreadCount })
                            ?? CommandBarModel(defaultThreads: { [settingsVM] in settingsVM.settings.defaultThreadCount }))
        _addOptions = State(initialValue: AddDownloadViewModel(environment: appEnvironment, settings: appEnvironment.settings))
        _toasts = State(initialValue: ToastCenter(lifetime: DemoMode.isOn ? .seconds(3600) : .seconds(6)))
    }

    // MARK: Derived

    private var layout: DownloadsLayout {
        DownloadsLayout.make(items: listVM.allRows, hostLimits: hostLimits.limits)
    }

    private var chips: [ConnectionChip] {
        ConnectionsSummary.chips(links: connections.links, totals: listVM.linkTotals,
                                 totalSpeed: listVM.totalSpeed, bonding: settingsVM.settings.bonding)
    }

    /// "Wi-Fi + iPhone together", for the add panel.
    private var downloadUsing: String {
        let label = ConnectionsSummary.toolbarLabel(chips, combining: settingsVM.settings.bonding.enabled)
        if label.contains("+") { return label + " together" }
        return chips.isEmpty ? "Your internet connection" : label
    }

    private var canStartNow: Bool {
        layout.downloading.count < settingsVM.settings.maxConcurrentDownloads
    }

    private var actions: DownloadActions {
        DownloadActions(
            pause: { listVM.pause($0) },
            resume: { listVM.resume($0) },
            cancel: { listVM.cancel($0) },
            remove: { id, delete in listVM.remove(id, deleteFile: delete) },
            setThreads: { listVM.setThreads($0, $1) },
            setPriority: { listVM.setPriority($0, $1) },
            move: { listVM.move($0, $1) },
            copyDiagnostics: { listVM.copyDiagnostics($0) },
            chooseFiles: { filePickerRow = $0 },
            showDetails: { row in
                page = .downloads
                selectedID = row.id
                withAnimation(motion.animation(.heroExpand)) { detailsExpanded = true }
            },
            select: { id in withAnimation(motion.animation(.heroPromote)) { selectedID = id } },
            startNow: { row in
                // No "start regardless" in the engine: high priority plus the
                // top of the queue starts it now if a slot is free, else next.
                listVM.setPriority(row.id, .high)
                listVM.move([row.id], .top)
            }
        )
    }

    // MARK: Body

    var body: some View {
        let layout = layout
        NavigationSplitView {
            SidebarView(page: $page, layout: layout, downloadingCount: layout.downloading.count,
                        totalSpeed: listVM.totalSpeed)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("sidebar")
                .navigationSplitViewColumnWidth(min: 200, ideal: Theme.Size.sidebarWidth, max: 260)
        } detail: {
            detail(layout)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.paper2)
                .overlay(alignment: .bottomTrailing) { toastOverlay }
                .navigationTitle(page.title)
                .navigationSubtitle(subtitle(layout))
                .toolbar { toolbar(layout) }
        }
        .sheet(isPresented: Binding(
            get: { mediaPick.isPresented },
            set: { if !$0 { mediaPick.cancel() } }
        )) {
            MediaPickSheet(model: mediaPick).themedRoot()
                .presentationBackground(theme.sheet)
        }
        .sheet(isPresented: Binding(
            get: { authPrompt.isPresented },
            set: { if !$0 { authPrompt.cancel() } }
        )) {
            AuthPromptSheet(model: authPrompt).themedRoot()
                .presentationBackground(theme.sheet)
        }
        .sheet(isPresented: Binding(
            get: { appEnvironment.torrentSetup.isPresented },
            set: { if !$0 { appEnvironment.torrentSetup.cancel() } }
        )) {
            TorrentSetupSheet(model: appEnvironment.torrentSetup).themedRoot()
                .presentationBackground(theme.sheet)
        }
        .sheet(item: $filePickerRow) { row in
            TorrentFilePickerSheet(
                filename: row.filename,
                files: row.torrentFiles ?? [],
                isPresented: Binding(get: { filePickerRow != nil }, set: { if !$0 { filePickerRow = nil } }),
                onApply: { listVM.updateTorrentFileSelection(row.id, selectedIndices: $0) }
            )
            .themedRoot()
            .presentationBackground(theme.sheet)
        }
        .task {
            if !DemoMode.isOn { connections.start() }
            hostLimits.start()
        }
        .task {
            if DemoMode.isOn { DemoMode.prepare(copiedLink: copiedLink, toasts: toasts, openConnections: { showingConnections = true },
                                                 openSettings: { openSettings() }) }
            await DemoMode.snapshotIfRequested()
        }
        // The open card is always the inspector's target, so its speed history
        // is ready the moment Details opens.
        .onChange(of: layout.hero(selected: selectedID)?.id, initial: true) { _, id in
            inspector.setTarget(id)
            inspector.isPresented = id != nil
        }
        .onChange(of: listVM.allRows, initial: true) { _, rows in
            toasts.rowsChanged(rows)
            if let id = selectedID, !rows.contains(where: { $0.id == id && $0.status == .downloading }) {
                selectedID = nil
            }
        }
        .onChange(of: page) { _, new in
            if new == .books, bookModel == nil { bookModel = appEnvironment.bookBrowser() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .pasteIntoCommandBar)) { note in
            guard let text = note.object as? String else { return }
            commandBar.text = text
            commandBar.textChanged()
            NotificationCenter.default.post(name: .focusCommandBar, object: nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: .clearCompleted)) { _ in listVM.clearCompleted() }
        .onAppear(perform: installPasteMonitor)
        .onDisappear(perform: removePasteMonitor)
        .onDrop(of: [.fileURL, .url, .text], isTargeted: $isDropTargeted) { providers in
            handleDroppedProviders(providers)
        }
    }

    @ViewBuilder
    private func detail(_ layout: DownloadsLayout) -> some View {
        switch page {
        case .downloads:
            DownloadsPage(layout: layout, allRows: listVM.allRows, inspector: inspector, actions: actions,
                          selectedID: selectedID, detailsExpanded: $detailsExpanded,
                          connectionsExpanded: $connectionsExpanded, canStartNow: canStartNow,
                          copiedLink: copiedLink, isDropTargeted: isDropTargeted,
                          showFinished: { page = .finished },
                          showNeedsALook: { page = .needsALook },
                          browseBooks: { page = .books },
                          addCopiedLink: { appEnvironment.add(url: $0) })
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("downloadsPage")
        case .finished:
            FinishedPage(finished: layout.finished, actions: actions, filters: $finishedFilters,
                         search: $finishedSearch, clearList: { listVM.clearCompleted() })
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("finishedPage")
        case .needsALook:
            NeedsLookPage(items: layout.needsALook, forgotten: hostLimits.forgotten, perform: perform)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("needsALookPage")
        case .books:
            if let bookModel {
                BookBrowserView(model: bookModel)
            } else {
                ProgressView().onAppear { bookModel = appEnvironment.bookBrowser() }
            }
        }
    }

    private func subtitle(_ layout: DownloadsLayout) -> String {
        switch page {
        case .downloads:
            var parts: [String] = []
            if !layout.downloading.isEmpty { parts.append("\(layout.downloading.count) downloading") }
            if !layout.upNext.isEmpty { parts.append("\(layout.upNext.count) up next") }
            if !layout.paused.isEmpty { parts.append("\(layout.paused.count) paused") }
            return parts.isEmpty ? "Nothing downloading" : parts.joined(separator: " · ")
        case .finished:
            let count = layout.finished.count
            return count == 1 ? "1 download" : "\(count) downloads"
        case .needsALook:
            let count = layout.needsALook.count
            return count == 0 ? "All good" : count == 1 ? "1 download" : "\(count) downloads"
        case .books:
            return "From free public libraries"
        }
    }

    @ToolbarContentBuilder
    private func toolbar(_ layout: DownloadsLayout) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            CommandBar(model: commandBar, addOptions: addOptions, downloadUsing: downloadUsing,
                       searchBooks: searchBooks)
        }
        .sharedBackgroundVisibility(.hidden)
        if !connections.links.isEmpty {
            ToolbarItem(placement: .primaryAction) {
                ConnectionsToolbarButton(connections: connections, listVM: listVM, settingsVM: settingsVM,
                                         isPresented: $showingConnections)
            }
            .sharedBackgroundVisibility(.hidden)
        }
        if !layout.downloading.isEmpty || !layout.upNext.isEmpty || !layout.paused.isEmpty {
            ToolbarItem(placement: .primaryAction) {
                let running = !layout.downloading.isEmpty || !layout.upNext.isEmpty
                Button {
                    running ? listVM.pauseAll() : listVM.resumeAll()
                } label: {
                    Label(running ? "Pause all" : "Resume all", systemImage: running ? "pause" : "play")
                }
                .buttonStyle(.app(.secondary))
                .help(running ? "Pause every download" : "Resume every paused download")
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }

    @ViewBuilder
    private var toastOverlay: some View {
        if let toast = toasts.current {
            CompletionToast(toast: toast, center: toasts)
                .padding(.trailing, 22)
                .padding(.bottom, 20)
                .transition(motion.reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8)))
                .id(toast.id)
        }
    }

    // MARK: Actions

    private func searchBooks(_ query: String) {
        let model = bookModel ?? appEnvironment.bookBrowser()
        bookModel = model
        page = .books
        model.searchText = query
        model.runSearch()
    }

    /// One handler for every "Needs a look" button.
    private func perform(_ action: StatusCopy.Action, _ item: NeedsLookItem) {
        let row = item.row
        switch action {
        case .tryNow:
            listVM.resume(row.id)
        case .pause:
            listVM.pause(row.id)
        case .remove:
            listVM.remove(row.id)
        case .pasteNewLink:
            // There is no engine call to swap a download's address, so this
            // focuses the add field; the old row stays until it's removed.
            page = .downloads
            NotificationCenter.default.post(name: .focusCommandBar, object: nil)
        case .learnHow:
            // TODO: link a "Port forwarding for torrents" help page once one
            // exists. Until then, Settings ▸ Torrents holds the router
            // port-mapping switch and the port range.
            SettingsTab.select(.torrents)
            openSettings()
        case .forgetLimit:
            if let host = row.url.host {
                hostLimits.forgotten.insert(row.id)
                Task {
                    await HostCapStore.shared.clear(host: host)
                    await HostCapStore.shared.flushNow()
                }
            }
        case .details:
            actions.showDetails(row)
        }
    }

    // MARK: Paste anywhere

    /// ⌘V with no text field focused fills the add field.
    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v",
                  !(event.window?.firstResponder is NSText),
                  let text = NSPasteboard.general.string(forType: .string),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return event }
            NotificationCenter.default.post(name: .pasteIntoCommandBar, object: text)
            return nil
        }
    }

    private func removePasteMonitor() {
        if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
        pasteMonitor = nil
    }

    // MARK: Drop

    /// Handle URLs / text dropped onto the app window. Returns true if any
    /// provider yielded a valid http(s) URL we enqueued.
    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        var enqueuedAny = false
        for provider in providers {
            if provider.canLoadObject(ofClass: URL.self) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    // A dropped .torrent file is a local file, not an http URL, so
                    // it has to be recognized before the http validation below.
                    if url.isFileURL, url.pathExtension.lowercased() == "torrent" {
                        Task { @MainActor in appEnvironment.addTorrent(torrentFile: url) }
                    } else if let valid = URLValidation.parsePlausibleHTTPURL(url.absoluteString) {
                        Task { @MainActor in appEnvironment.enqueue(url: valid) }
                    }
                }
                enqueuedAny = true
            } else if provider.canLoadObject(ofClass: NSString.self) {
                _ = provider.loadObject(ofClass: NSString.self) { str, _ in
                    guard let s = str as? String else { return }
                    // Magnets arrive as plain text far more often than as URLs.
                    if let magnet = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)),
                       magnet.scheme?.lowercased() == "magnet" {
                        Task { @MainActor in appEnvironment.addTorrent(magnet: magnet) }
                    } else if let valid = URLValidation.parsePlausibleHTTPURL(s) {
                        Task { @MainActor in appEnvironment.enqueue(url: valid) }
                    }
                }
                enqueuedAny = true
            }
        }
        return enqueuedAny
    }
}

extension Notification.Name {
    static let clearCompleted = Notification.Name("Macget.clearCompleted")
}

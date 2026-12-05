import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The one window: a scrolling "Stage & Shelf" in Moon haze. The command bar
/// sits in the toolbar; below it the summary strip, the Stage ("Now" and
/// "Up next") and the Library. No sidebar, no always-open inspector: the hero
/// expands in place, and any other download opens its detail in a popover.
struct MainWindowView: View {
    @Bindable var listVM: DownloadListViewModel
    let appEnvironment: AppEnvironment
    @Bindable var mediaPick: MediaPickModel
    @Bindable var authPrompt: AuthPromptModel
    let inspector: InspectorModel
    /// The app's one settings model; the connections popover writes through it.
    let settingsVM: SettingsViewModel
    let connections: ConnectionsModel

    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion

    @State private var commandBar: CommandBarModel
    @State private var addOptions: AddDownloadViewModel
    @State private var toasts: ToastCenter
    @State private var presenter: DetailPresenter

    @State private var lenses: Set<LibraryLens> = []
    @State private var librarySearch = ""
    @State private var selection: Set<UUID> = []
    @State private var pinnedHeroID: UUID?
    @State private var showAllActive = false
    @State private var heroExpanded = false
    @State private var deckExpanded = false
    @State private var isDropTargeted = false
    @State private var contentWidth: CGFloat = 1132
    @State private var showingBookBrowser = false
    @State private var filePickerRow: DownloadRowItem?
    @State private var pasteMonitor: Any?

    init(listVM: DownloadListViewModel, appEnvironment: AppEnvironment, mediaPick: MediaPickModel,
         authPrompt: AuthPromptModel, inspector: InspectorModel, settingsVM: SettingsViewModel,
         connections: ConnectionsModel) {
        self.listVM = listVM
        self.appEnvironment = appEnvironment
        self.mediaPick = mediaPick
        self.authPrompt = authPrompt
        self.inspector = inspector
        self.settingsVM = settingsVM
        self.connections = connections
        _commandBar = State(initialValue: CommandBarModel(defaultThreads: { [settingsVM] in settingsVM.settings.defaultThreadCount }))
        _addOptions = State(initialValue: AddDownloadViewModel(environment: appEnvironment, settings: appEnvironment.settings))
        _toasts = State(initialValue: ToastCenter(lifetime: DemoMode.isOn ? .seconds(3600) : .seconds(6)))
        _presenter = State(initialValue: DetailPresenter(inspector: inspector))
    }

    // MARK: Derived

    /// The Library field wins; otherwise a search typed into the command bar.
    private var effectiveSearch: String {
        librarySearch.isEmpty ? commandBar.searchQuery : librarySearch
    }

    private var layout: StageShelfLayout {
        StageShelfLayout.make(items: listVM.allRows, lenses: lenses, search: effectiveSearch,
                              pinnedHeroID: pinnedHeroID, showAllActive: showAllActive,
                              now: Date(), calendar: .current)
    }

    private var actions: DownloadActions {
        DownloadActions(
            pause: { listVM.pause($0) },
            resume: { listVM.resume($0) },
            cancel: { listVM.cancel($0) },
            remove: { id, delete in
                selection.remove(id)
                listVM.remove(id, deleteFile: delete)
            },
            setThreads: { listVM.setThreads($0, $1) },
            setPriority: { listVM.setPriority($0, $1) },
            move: { listVM.move($0, $1) },
            copyDiagnostics: { listVM.copyDiagnostics($0) },
            chooseFiles: { filePickerRow = $0 },
            showDetails: { row in
                if row.id == layout.hero?.id {
                    withAnimation(motion.animation(.heroExpand)) { heroExpanded = true }
                } else {
                    presenter.rowID = row.id
                }
            },
            promote: { row in
                withAnimation(motion.animation(.heroPromote)) { pinnedHeroID = row.id }
            }
        )
    }

    private var anyRunning: Bool {
        listVM.allRows.contains { $0.status == .downloading && !$0.isSeeding || $0.status == .queued }
    }

    // MARK: Body

    var body: some View {
        let layout = layout
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                SummaryStrip(totalSpeed: listVM.totalSpeed,
                             active: (layout.hero == nil ? 0 : 1) + layout.compact.count + layout.hiddenActiveCount,
                             queued: layout.upNext.count,
                             connections: connections, listVM: listVM, settingsVM: settingsVM)
                StageView(layout: layout, allRows: listVM.allRows, inspector: inspector, actions: actions,
                          width: contentWidth, heroExpanded: $heroExpanded, deckExpanded: $deckExpanded,
                          showAllActive: $showAllActive, isDropTargeted: isDropTargeted)
                    .padding(.top, 6)
                LibraryView(layout: layout, actions: actions, lenses: $lenses, search: $librarySearch,
                            selection: $selection, clearCompleted: { listVM.clearCompleted() })
                    .padding(.top, 4)
            }
            .padding(.horizontal, Theme.Spacing.windowInset)
            .padding(.bottom, 28)
            .onGeometryChange(for: CGFloat.self) { $0.size.width - 2 * Theme.Spacing.windowInset } action: {
                contentWidth = $0
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .background { ground }
        .overlay(alignment: .bottomTrailing) { toastOverlay }
        .environment(presenter)
        .toolbar { toolbar }
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .sheet(isPresented: $showingBookBrowser) {
            BookBrowserView(model: appEnvironment.bookBrowser(), isPresented: $showingBookBrowser)
                .themedRoot()
                .presentationBackground(theme.surface)
        }
        .sheet(isPresented: Binding(
            get: { mediaPick.isPresented },
            set: { if !$0 { mediaPick.cancel() } }
        )) {
            MediaPickSheet(model: mediaPick).themedRoot()
                .presentationBackground(theme.surface)
        }
        .sheet(isPresented: Binding(
            get: { authPrompt.isPresented },
            set: { if !$0 { authPrompt.cancel() } }
        )) {
            AuthPromptSheet(model: authPrompt).themedRoot()
                .presentationBackground(theme.surface)
        }
        .sheet(isPresented: Binding(
            get: { appEnvironment.torrentSetup.isPresented },
            set: { if !$0 { appEnvironment.torrentSetup.cancel() } }
        )) {
            TorrentSetupSheet(model: appEnvironment.torrentSetup).themedRoot()
                .presentationBackground(theme.surface)
        }
        .sheet(item: $filePickerRow) { row in
            TorrentFilePickerSheet(
                filename: row.filename,
                files: row.torrentFiles ?? [],
                isPresented: Binding(get: { filePickerRow != nil }, set: { if !$0 { filePickerRow = nil } }),
                onApply: { listVM.updateTorrentFileSelection(row.id, selectedIndices: $0) }
            )
            .themedRoot()
            .presentationBackground(theme.surface)
        }
        .task { connections.start() }
        .task {
            if DemoMode.isOn { DemoMode.showToast(toasts) }
            await DemoMode.snapshotIfRequested()
        }
        // The hero is always the inspector's target while the window is open,
        // except while another download's detail popover is showing.
        .onChange(of: [layout.hero?.id, presenter.rowID], initial: true) { _, _ in
            let target = presenter.rowID ?? layout.hero?.id
            inspector.setTarget(target)
            inspector.isPresented = target != nil
        }
        .onChange(of: listVM.allRows, initial: true) { _, rows in
            toasts.rowsChanged(rows)
            if let pinned = pinnedHeroID, !rows.contains(where: { $0.id == pinned && StageShelfLayout.isOnStage($0) }) {
                pinnedHeroID = nil
            }
        }
        .onChange(of: layout.hero?.id) { _, _ in heroExpanded = false }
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

    private var ground: some View {
        ZStack {
            theme.groundGradient
            GrainOverlay()
        }
        .ignoresSafeArea()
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

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            CommandBar(model: commandBar,
                       add: { appEnvironment.add(url: $0) },
                       addOptions: {
                           AnyView(AddOptionsPanel(vm: addOptions) { commandBar.isExpanded = false }
                               .onAppear {
                                   if let url = commandBar.addableURL { addOptions.urlString = url.absoluteString }
                               })
                       })
            .frame(minWidth: 320, idealWidth: Theme.Size.commandMaxWidth, maxWidth: Theme.Size.commandMaxWidth)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { showingBookBrowser = true } label: {
                Label("Browse Books", systemImage: "books.vertical")
            }
            .keyboardShortcut("b", modifiers: [.command, .shift])
            .help("Browse Book Catalogs (⇧⌘B)")

            Button {
                anyRunning ? listVM.pauseAll() : listVM.resumeAll()
            } label: {
                Label(anyRunning ? "Pause All" : "Resume All", systemImage: anyRunning ? "pause.fill" : "play.fill")
                    .contentTransition(motion.reduceMotion ? .identity : .symbolEffect(.replace))
            }
            .help(anyRunning ? "Pause All Active Downloads" : "Resume All Paused Downloads")

            SettingsLink { Label("Settings", systemImage: "gearshape") }
                .help("Settings (⌘,)")
        }
    }

    // MARK: Paste anywhere

    /// ⌘V with no text field focused fills the command bar.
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

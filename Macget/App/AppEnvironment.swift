import Foundation
import OSLog

/// Single dependency container for the app. Built once in `MacgetApp.init` and
/// passed down to views.
@MainActor
final class AppEnvironment {
    let store: DownloadStore
    let engine: DownloadEngine
    let updater: UpdaterController
    let clipboardWatcher: ClipboardWatcher
    /// The browser-extension inbox. Lazy so its `decide` closure can reach
    /// `self` for the current settings.
    private(set) lazy var captureInbox = CaptureInbox { [weak self] envelope in
        await self?.decideCapture(envelope) ?? .reject(.captureDisabled)
    }
    let servicesProvider: DownloadServicesProvider
    /// Drives the per-download video quality picker sheet.
    let mediaPick = MediaPickModel()
    /// Drives the credential prompt for password-protected downloads.
    let authPrompt = AuthPromptModel()
    var settings: AppSettings
    /// Set by the shared `SettingsViewModel`; see `SettingsHost`.
    var onSettingsChanged: ((AppSettings) -> Void)?

    init() {
        let store = DownloadStore()
        let initialSettings = SettingsStore.load()
        self.store = store
        self.settings = initialSettings
        let engine = DownloadEngine(store: store, settings: initialSettings, statsLog: .shared)
        self.engine = engine
        self.updater = UpdaterController()
        self.clipboardWatcher = ClipboardWatcher()
        self.clipboardWatcher.setEnabled(initialSettings.clipboardWatchEnabled)
        self.servicesProvider = DownloadServicesProvider()
        // Self-capturing handlers are assigned after the stored-property phase so
        // they can reference `self` (which is fully initialized by this point).
        self.servicesProvider.onURL = { [weak self] url in
            self?.add(url: url)
        }
        self.captureInbox.onAccepted = { [weak self] action in
            self?.runAcceptedCapture(action)
        }
        // Route the engine's credential requests to the prompt sheet.
        // Built outside the Task so the Task itself never captures `self`.
        let engineRef = engine
        let authHandler: @Sendable (UUID, SignIn) async -> Void = { [weak self] id, signIn in
            await self?.presentAuthPrompt(downloadID: id, signIn: signIn)
        }
        Task { await engineRef.setAuthHandler(authHandler) }
        applyExtensionBridgeState(for: initialSettings)
    }

    /// Show the username/password sheet for a download whose server or proxy wants
    /// one. On submit, store the credential (Keychain if "remember", else
    /// session-only) and resume the downloads that wait for it.
    private func presentAuthPrompt(downloadID: UUID, signIn: SignIn) {
        authPrompt.onSubmit = { request, user, password, remember in
            let key = request.signIn.key
            if remember {
                CredentialStore.shared.save(host: key, user: user, password: password)
            } else {
                CredentialStore.shared.saveSession(host: key, user: user, password: password)
            }
            Task { for id in request.downloadIDs { await self.engine.resume(id) } }
        }
        authPrompt.present(
            downloadID: downloadID,
            signIn: signIn,
            suggestedUser: CredentialStore.shared.username(forHost: signIn.key) ?? ""
        )
    }

    /// Single media-aware entry point for every "a user gave us a URL" path
    /// (Add sheet, clipboard, drag-drop, Services, `macget://`). Video URLs open
    /// the quality picker; everything else becomes a normal HTTP file download.
    /// HTTP-file parameters (filename/threads/checksum) are ignored for media —
    /// yt-dlp owns chunking and naming there.
    func add(url: URL,
             destinationFolder: URL? = nil,
             filename: String? = nil,
             threadCount: Int? = nil,
             startImmediately: Bool? = nil,
             requestHeaders: [String: String]? = nil,
             checksum: ChecksumSpec? = nil,
             title: String? = nil) {
        let dest = destinationFolder ?? settings.defaultDestination
        // Magnets are checked before everything else — they aren't http(s), so no
        // other path would know what to do with them.
        if url.scheme?.lowercased() == "magnet" {
            addTorrent(magnet: url, destinationFolder: dest)
            return
        }
        if url.pathExtension.lowercased() == "torrent" {
            if url.isFileURL {
                addTorrent(torrentFile: url, destinationFolder: dest)
            } else {
                // A remote .torrent (archive.org's per-item file, a tracker link)
                // is metainfo, not content — fetching it as a plain download would
                // just leave a .torrent sitting in Downloads.
                addTorrent(remoteTorrent: url, destinationFolder: dest)
            }
            return
        }
        if MediaURLClassifier.isMediaURL(url) {
            enableMediaExtractionIfNeeded()
            startMediaPick(pageURL: url, destinationFolder: dest, title: title, headers: requestHeaders)
            return
        }
        Task {
            await engine.add(
                url: url,
                destinationFolder: dest,
                filename: filename,
                threadCount: threadCount,
                startImmediately: startImmediately,
                requestHeaders: requestHeaders,
                checksum: checksum
            )
        }
    }

    /// Enqueue a URL coming from any external entry point (NSServices, macget://,
    /// drag-drop, Dock-icon drop). Always uses the latest persisted default destination.
    func enqueue(url: URL) {
        add(url: url)
    }

    // MARK: - Torrents

    /// Drives the "turn on torrent support" acknowledgement + aria2 install.
    let torrentSetup = TorrentSetupModel()

    /// Enqueue a magnet link. Gated behind the (off-by-default) torrent setting,
    /// because starting a torrent also uploads and opens a listening port — the
    /// user has to opt in first.
    func addTorrent(magnet: URL, destinationFolder: URL? = nil) {
        let dest = destinationFolder ?? settings.defaultDestination
        let name = MagnetLink.parse(magnet)?.provisionalName
        requireTorrentSupport { [weak self] in
            guard let self else { return }
            Task {
                await self.engine.addTorrent(
                    magnet: magnet,
                    destinationFolder: dest,
                    suggestedName: name
                )
            }
        }
    }

    /// Enqueue a `.torrent` file from disk. The bytes are read now and persisted
    /// on the download, so a resume after relaunch doesn't need the original file
    /// to still be there.
    func addTorrent(torrentFile url: URL, destinationFolder: URL? = nil) {
        let dest = destinationFolder ?? settings.defaultDestination
        // A security-scoped resource is needed for files chosen via a panel/drop.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            Log.app.error("Could not read torrent file at \(url.path, privacy: .public)")
            return
        }
        let name = url.deletingPathExtension().lastPathComponent
        requireTorrentSupport { [weak self] in
            guard let self else { return }
            Task {
                await self.engine.addTorrent(
                    torrentData: data,
                    destinationFolder: dest,
                    suggestedName: name
                )
            }
        }
    }

    /// Fetch a `.torrent` over HTTP and enqueue it. Used for archive.org's
    /// per-item torrents and for any `.torrent` link the user adds.
    func addTorrent(remoteTorrent url: URL, destinationFolder: URL? = nil) {
        let dest = destinationFolder ?? settings.defaultDestination
        let name = url.deletingPathExtension().lastPathComponent
        requireTorrentSupport { [weak self] in
            guard let self else { return }
            Task {
                do {
                    // Metadata session: a .torrent is a few KB and backs a UI
                    // action, so it must fail fast rather than wait for network.
                    let (data, response) = try await URLSessionFactory.metadata.data(from: url)
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        Log.app.error("Torrent fetch failed: HTTP \(http.statusCode)")
                        return
                    }
                    await self.engine.addTorrent(
                        torrentData: data,
                        destinationFolder: dest,
                        suggestedName: name
                    )
                } catch {
                    Log.app.error("Could not fetch torrent \(url.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    /// Run `action` once torrents are enabled and aria2 is present, prompting for
    /// both if needed. Unlike media extraction — which is silently switched on —
    /// this always asks, because BitTorrent uploads on the user's connection.
    private func requireTorrentSupport(then action: @escaping () -> Void) {
        if settings.torrentsEnabled, TorrentToolInstaller.isInstalled {
            action()
            return
        }
        torrentSetup.present(alreadyAcknowledged: settings.torrentsEnabled) { [weak self] in
            guard let self else { return }
            if !self.settings.torrentsEnabled {
                var updated = self.settings
                updated.torrentsEnabled = true
                self.updateSettings(updated)
            }
            action()
        }
    }

    // MARK: - Book catalogs

    /// Built on first use so users who never open the browser never construct an
    /// OPDS client — and so browse position survives closing and reopening the sheet.
    private var bookBrowserModel: BookBrowserModel?

    func bookBrowser() -> BookBrowserModel {
        if let existing = bookBrowserModel {
            // Settings may have added/removed catalogs since the sheet last closed.
            existing.refreshSources()
            return existing
        }
        let model = BookBrowserModel { [weak self] entry, link in
            self?.addBook(entry: entry, link: link)
        }
        // Internet Archive items expose a per-item .torrent covering every file —
        // the one place the catalog and torrent features meet.
        model.onDownloadTorrent = { [weak self] _, torrentURL in
            self?.add(url: torrentURL)
        }
        bookBrowserModel = model
        return model
    }

    /// Enqueue a book chosen in the catalog browser.
    ///
    /// Goes straight to `engine.add` rather than through `add(url:)`: the media
    /// classifier is for pages that *might* be video, and a catalog acquisition
    /// link is already a known book file. The filename is ours because catalogs
    /// routinely serve `2701.epub` or `download?id=84`.
    func addBook(entry: CatalogEntry, link: AcquisitionLink) {
        let filename = BookFilename.make(
            title: entry.title,
            authors: entry.authors,
            format: link.format
        )
        let dest = settings.defaultDestination
        Task {
            await engine.add(
                url: link.url,
                destinationFolder: dest,
                filename: filename,
                userSpecifiedFilename: true
            )
        }
    }

    /// "Download videos" is off by default. When a recognized video URL is added
    /// directly, silently turn it on (decided behavior) so the picker can proceed.
    /// Note: this also starts the shared extension bridge via `updateSettings`.
    private func enableMediaExtractionIfNeeded() {
        guard !settings.mediaExtractionEnabled else { return }
        var updated = settings
        updated.mediaExtractionEnabled = true
        updateSettings(updated)
    }

    // MARK: - Browser capture

    /// Decide one browser capture inside the host's time budget: the policy
    /// first, then (for a file) a probe capped at 2 s or the remaining budget,
    /// whichever is shorter. Anything refused stays in the browser.
    private func decideCapture(_ envelope: CaptureEnvelope) async -> CaptureDecision {
        let precheck = CapturePolicy.precheck(
            envelope,
            browserCaptureEnabled: settings.browserCaptureEnabled,
            mediaExtractionEnabled: settings.mediaExtractionEnabled,
            now: Date()
        )
        switch precheck {
        case .reject(let reason):
            return .reject(reason)
        case .acceptMedia(let action):
            return .accept(action)
        case .needsProbe(let action):
            guard case .file(let url, _, let headers) = action else { return .reject(.invalid) }
            let remaining = envelope.deadline - CapturePolicy.deadlineMargin - Date().timeIntervalSince1970
            let budget = min(2.0, remaining)
            guard budget > 0 else { return .reject(.late) }
            let probe = await Self.probe(url: url, headers: headers, timeout: budget)
            return CapturePolicy.judge(action, probe: probe)
        }
    }

    /// `RangeProbe.probe` raced against a timer.
    private nonisolated static func probe(url: URL,
                                          headers: [String: String],
                                          timeout: TimeInterval) async -> Result<RangeProbeResult, Error> {
        do {
            let result = try await withThrowingTaskGroup(of: RangeProbeResult.self) { group in
                group.addTask {
                    try await RangeProbe.probe(url: url,
                                               headers: headers.isEmpty ? nil : headers,
                                               session: URLSessionFactory.metadata)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(timeout))
                    throw URLError(.timedOut)
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { throw URLError(.timedOut) }
                return first
            }
            return .success(result)
        } catch {
            return .failure(error)
        }
    }

    /// Run a capture the inbox has already acknowledged. A file goes straight to
    /// the engine — never through `add(url:)`, whose media classifier must not
    /// see browser file captures.
    private func runAcceptedCapture(_ action: CaptureAction) {
        switch action {
        case .file(let url, let filename, let headers):
            let dest = settings.defaultDestination
            Task {
                await engine.add(
                    url: url,
                    destinationFolder: dest,
                    filename: filename,
                    requestHeaders: headers.isEmpty ? nil : headers
                )
            }
        case .media(let pageURL, let title, let headers):
            startMediaPick(pageURL: pageURL, title: title, headers: headers.isEmpty ? nil : headers)
        }
    }

    /// Present the quality picker for a video: probe formats, then on a user pick
    /// enqueue the media download with the chosen yt-dlp selector. `destinationFolder`
    /// lets the Add sheet's chosen folder win over the default.
    func startMediaPick(pageURL: URL,
                        destinationFolder: URL? = nil,
                        title: String?,
                        headers: [String: String]?) {
        // The picker holds a single session; ignore a second media URL while one
        // is already on screen (v1 limitation).
        guard !mediaPick.isPresented else {
            Log.app.info("A quality picker is already open — ignoring the new media URL.")
            return
        }
        let dest = destinationFolder ?? settings.defaultDestination
        mediaPick.onPick = { [weak self] option in
            guard let self else { return }
            // Read the resolved title synchronously — `pick()` nils the session
            // right after invoking this closure. Falls back to the original title.
            let resolvedTitle = self.mediaPick.session?.title ?? title
            Task {
                await self.engine.addMedia(
                    pageURL: pageURL,
                    destinationFolder: dest,
                    title: resolvedTitle,
                    formatSelector: option.selector,
                    requestHeaders: headers
                )
            }
        }
        // Playlist confirm: fan out one media download per selected entry, all at
        // the same generic quality (per-entry probing would be too slow).
        mediaPick.onPickPlaylist = { [weak self] entries, quality in
            guard let self else { return }
            for entry in entries {
                guard let entryURL = entry.resolvedURL(relativeTo: pageURL) else { continue }
                let entryTitle = entry.title
                Task {
                    await self.engine.addMedia(
                        pageURL: entryURL,
                        destinationFolder: dest,
                        title: entryTitle,
                        formatSelector: quality.selector,
                        requestHeaders: headers
                    )
                }
            }
        }
        mediaPick.present(pageURL: pageURL, title: title)

        let isPlaylist = MediaURLClassifier.isLikelyPlaylist(pageURL)
        Task { @MainActor in
            if isPlaylist {
                switch await self.probePlaylistEntries(pageURL: pageURL, headers: headers) {
                case .success(let entries):
                    self.mediaPick.setPlaylist(entries, title: nil)
                case .failure(let error):
                    let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    self.mediaPick.setFailed(msg)
                }
            } else {
                switch await self.probeMedia(pageURL: pageURL, headers: headers) {
                case .success(let info):
                    self.mediaPick.setReady(info.pickerOptions, title: info.title)
                case .failure(let error):
                    let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    self.mediaPick.setFailed(msg)
                }
            }
        }
    }

    /// Resolve tools (fetching Deno for YouTube if needed) and probe the page for
    /// available formats.
    private func probeMedia(pageURL: URL, headers: [String: String]?) async -> Result<MediaInfo, Error> {
        guard var tools = MediaToolLocator.locate() else {
            return .failure(MediaError.toolsUnavailable)
        }
        if tools.deno == nil, MediaExtractionJob.needsJSRuntime(pageURL),
           let deno = try? await MediaToolInstaller.shared.ensureDeno() {
            tools = MediaTools(ytDlp: tools.ytDlp, ffmpegDir: tools.ffmpegDir, deno: deno, source: tools.source)
        }
        do {
            let info = try await YtDlpRunner(tools: tools).probe(pageURL: pageURL, headers: headers)
            return .success(info)
        } catch {
            return .failure(error)
        }
    }

    /// Resolve tools and list a playlist's entries (flat, no per-video probing).
    private func probePlaylistEntries(pageURL: URL, headers: [String: String]?) async -> Result<[PlaylistEntry], Error> {
        guard var tools = MediaToolLocator.locate() else {
            return .failure(MediaError.toolsUnavailable)
        }
        if tools.deno == nil, MediaExtractionJob.needsJSRuntime(pageURL),
           let deno = try? await MediaToolInstaller.shared.ensureDeno() {
            tools = MediaTools(ytDlp: tools.ytDlp, ffmpegDir: tools.ffmpegDir, deno: deno, source: tools.source)
        }
        do {
            let entries = try await YtDlpRunner(tools: tools).probePlaylist(pageURL: pageURL, headers: headers)
            return .success(entries)
        } catch {
            return .failure(error)
        }
    }

    func updateSettings(_ newSettings: AppSettings) {
        let bridgeChanged = extensionBridgeNeeded(newSettings) != extensionBridgeNeeded(settings)
        self.settings = newSettings
        SettingsStore.save(newSettings)
        Task { await engine.updateSettings(newSettings) }
        clipboardWatcher.setEnabled(newSettings.clipboardWatchEnabled)
        if bridgeChanged {
            applyExtensionBridgeState(for: newSettings)
        }
        onSettingsChanged?(newSettings)
    }

    /// The extension talks to Macget through one native-messaging host + inbox
    /// watcher, shared by file capture AND media (video) captures. Either feature
    /// being on means the bridge must be running. With only media on, file
    /// captures still reach the inbox and are refused by `CapturePolicy`
    /// (`captureDisabled`), so the browser keeps them.
    private func extensionBridgeNeeded(_ s: AppSettings) -> Bool {
        s.browserCaptureEnabled || s.mediaExtractionEnabled
    }

    /// Start/stop inbox watching and install/remove the native-messaging host
    /// manifests to match whether any extension feature needs them.
    private func applyExtensionBridgeState(for settings: AppSettings) {
        let enabled = extensionBridgeNeeded(settings)
        captureInbox.setEnabled(enabled)
        if enabled {
            NativeMessagingInstaller.install()
        } else {
            NativeMessagingInstaller.uninstall()
        }
    }
}

extension AppEnvironment: SettingsHost {}

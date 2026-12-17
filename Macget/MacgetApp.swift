import SwiftUI

@main
struct MacgetApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    @State private var environment: AppEnvironment
    @State private var listVM: DownloadListViewModel
    @State private var settingsVM: SettingsViewModel
    @State private var inspector: InspectorModel
    @State private var connections = ConnectionsModel()
    @State private var hostLimits: HostLimitWatcher

    init() {
        let env = AppEnvironment()
        let list = DownloadListViewModel(engine: env.engine)
        _environment = State(initialValue: env)
        _listVM = State(initialValue: list)
        _settingsVM = State(initialValue: SettingsViewModel(environment: env, initial: env.settings))
        _inspector = State(initialValue: InspectorModel(engine: env.engine, list: list))
        _hostLimits = State(initialValue: HostLimitWatcher(engine: env.engine, list: list))
    }

    var body: some Scene {
        WindowGroup {
            MainWindowView(listVM: listVM, appEnvironment: environment, mediaPick: environment.mediaPick, authPrompt: environment.authPrompt, inspector: inspector,
                           settingsVM: settingsVM, connections: connections, hostLimits: hostLimits)
                .frame(minWidth: 900, minHeight: 600)
                .themedRoot()
                .task {
                    appDelegate.environment = environment
                    // Demo data (Debug only) never bootstraps the engine, so the
                    // real queue is neither loaded, resumed nor written.
                    if DemoMode.isOn {
                        DemoMode.load(list: listVM, inspector: inspector, hostLimits: hostLimits,
                                      connections: connections, settings: settingsVM)
                        appDelegate.installStatusBar(listVM: listVM)
                        return
                    }
                    listVM.bootstrap()
                    appDelegate.installStatusBar(listVM: listVM)
                    environment.clipboardWatcher.onURLDetected = { url in
                        Task { @MainActor in
                            environment.add(url: url)
                        }
                    }
                }
                // Claim every external event for the window that already exists,
                // so a magnet click reuses it instead of opening a second one.
                //
                // The matching scene-level `.handlesExternalEvents(matching:)` is
                // deliberately absent: an empty set there suppresses window
                // creation at *cold* launch too, and since the environment is
                // wired up in `ContentView`'s `.task`, a windowless launch never
                // wires anything up and the magnet that started the app is lost.
                //
                // Incoming URLs are handled entirely by
                // `AppDelegate.application(_:open:)`. There is deliberately no
                // `.onOpenURL` here — with both in place each magnet was enqueued
                // twice, and the loser came back as "already in the queue".
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .defaultSize(width: 1280, height: 800)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Macget") {
                    NSApplication.shared.orderFrontStandardAboutPanel(nil)
                }
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    environment.updater.checkForUpdates()
                }
                .disabled(!environment.updater.canCheckForUpdates)
            }
            CommandGroup(replacing: .newItem) {
                Button("Add Download…") {
                    NotificationCenter.default.post(name: .openAddDownload, object: nil)
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            CommandGroup(after: .newItem) {
                Button("Paste a Link…") {
                    NotificationCenter.default.post(name: .focusCommandBar, object: nil)
                }
                .keyboardShortcut("l", modifiers: .command)
                Divider()
                Button("Clear Finished") {
                    NotificationCenter.default.post(name: .clearCompleted, object: nil)
                }
            }
        }

        Settings {
            SettingsView(vm: settingsVM, connections: connections)
                .themedRoot()
        }
        .defaultSize(width: 720, height: 660)
        .windowResizability(.contentMinSize)
    }
}

extension Notification.Name {
    static let openAddDownload = Notification.Name("Macget.openAddDownload")
}

import SwiftUI

/// The app's entry point, in a file of its own: the tests (scripts/test.sh) build everything else with their own.
@main
struct NearloopApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var server = ServerController.shared
    /// View › Zoom: the window is rebuilt at a new zoom so every view makes its fonts at the new size (Zoom.swift).
    @AppStorage(Zoom.key) private var zoom = 1.0

    init() { Prefs.migrate() }

    var body: some Scene {
        Window("Nearloop", id: "main") {
            MainWindow().font(.body).id(zoom).tint(Color(red: 0.29, green: 0.55, blue: 0.76))
        }
        .defaultSize(width: 1180, height: 800)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) { CheckForUpdatesButton() }
            // Settings is a page of the main window, so ⌘, opens it there.
            CommandGroup(replacing: .appSettings) { OpenSettingsButton() }
            CommandGroup(after: .newItem) {
                Button("Add Model Folder…") { AppStore.shared.addLibrary() }.keyboardShortcut("o")
            }
            CommandGroup(after: .toolbar) { ZoomButtons() }
            CommandMenu("Go") { GoMenu() }
        }
        MenuBarExtra {
            MenuBarContent()
        } label: {
            Image(nsImage: MenuBarIcon.image(active: server.phase == .ready))
        }
    }
}

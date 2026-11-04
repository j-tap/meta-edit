import AppKit
import SwiftUI

@main
struct MetaEditApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private let state = AppState.shared
    private let localizer = Localizer.shared

    var body: some Scene {
        Window("MetaEdit", id: "main") {
            ContentView()
                .environment(state)
                .environment(\.locale, localizer.locale)
                .frame(minWidth: 860, minHeight: 540)
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            CommandGroup(after: .appInfo) {
                if AppUpdater.shared.isConfigured {
                    Button(tr("Check for Updates…")) { AppUpdater.shared.checkForUpdates() }
                }
            }
            CommandGroup(replacing: .newItem) {
                Button(tr("Open…")) { state.openPanel() }
                    .keyboardShortcut(Shortcut.open)
                Button(tr("Add Folder…")) { state.openPanel(directoriesOnly: true) }
                    .keyboardShortcut(Shortcut.addFolder)
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button(tr("Select All Files")) { state.selectAllListed() }
                    .keyboardShortcut(Shortcut.selectAllFiles)
                    .disabled(state.files.isEmpty)
                Button(tr("Deselect All")) { state.selection = [] }
                    .keyboardShortcut(Shortcut.deselectAll)
                    .disabled(state.selection.isEmpty)
            }
            CommandMenu(tr("Tools")) {
                Button(tr("Clear Metadata…")) { state.requestClear() }
                    .disabled(!state.canClearSelected)
                Button(tr("Restore Original…")) { state.requestRestore() }
                    .disabled(!state.canRestoreSelected)
                Button(tr("Remove Original Copies…")) { state.requestRemovingCopies() }
                    .disabled(!state.canRestoreSelected)
                Divider()
                Button(tr("Names and Tags…")) { state.requestNames() }
                    .disabled(state.selection.isEmpty)
                Button(tr("Shift Dates…")) { state.requestDateShift() }
                    .disabled(state.selection.isEmpty)
            }
            CommandGroup(replacing: .saveItem) {
                Button(tr("Save")) { state.saveSelected() }
                    .keyboardShortcut(Shortcut.save)
                    .disabled(!state.canSaveSelected)
                Button(tr("Save All")) { state.saveAll() }
                    .keyboardShortcut(Shortcut.saveAll)
                    .disabled(!state.canSaveAll)
                Divider()
                Button(tr("Revert Selected")) { state.revertSelected() }
                    .disabled(!state.selectionIsDirty)
                Button(tr("Revert All")) { state.revertAll() }
                    .disabled(state.dirtyFiles.isEmpty)
                Divider()
                Button(tr("Remove from List")) { state.removeSelected() }
                    .keyboardShortcut(Shortcut.removeFromList)
                    .disabled(state.selection.isEmpty)
            }
        }
        Settings {
            SettingsView()
                .environment(state)
                .environment(localizer)
                .environment(\.locale, localizer.locale)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        AppUpdater.shared.start()
        NSUpdateDynamicServices()
    }

    /// The file manager command declared under NSServices in Info.plist.
    @MainActor @objc func createCleanCopy(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { AppState.shared.clearToCopiesNextToOriginals(urls) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        AppState.shared.addURLs(urls)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        AppState.shared.terminateReply()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

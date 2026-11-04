import Foundation
import Sparkle

/// Updates through Sparkle: checks GitHub Releases, verifies the signature, and installs only when the user agrees.
/// Does nothing in a build without a public key. See "Automatic updates" in apps/macos/README.md.
@MainActor
final class AppUpdater: NSObject, SPUUpdaterDelegate {
    static let shared = AppUpdater()

    private static let saveWaitInterval: Duration = .milliseconds(200)

    private var controller: SPUStandardUpdaterController?

    var isConfigured: Bool {
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        return !key.isEmpty && !key.hasPrefix("__")
    }

    var checksAutomatically: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }

    func start() {
        guard isConfigured, controller == nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    /// A relaunch must not cut a save short. Asking about unsaved changes is left to the usual quit dialog.
    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvoking installHandler: @escaping () -> Void) -> Bool {
        let isSaving = MainActor.assumeIsolated { AppState.shared.isSaving }
        guard isSaving else { return false }
        nonisolated(unsafe) let handler = installHandler
        Task { @MainActor in
            while AppState.shared.isSaving {
                try? await Task.sleep(for: Self.saveWaitInterval)
            }
            handler()
        }
        return true
    }
}

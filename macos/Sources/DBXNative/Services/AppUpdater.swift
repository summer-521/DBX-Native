import Foundation
import Observation

#if canImport(Sparkle)
import Sparkle
#endif

/// Manages application auto-updates via Sparkle 2 (with a graceful no-op fallback
/// when built via SwiftPM without the Sparkle package).
@Observable
@MainActor
final class AppUpdater {
    static let shared = AppUpdater()

    var canCheckForUpdates: Bool = false
    var automaticallyChecksForUpdates: Bool = true {
        didSet {
            #if canImport(Sparkle)
            updaterController?.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
            #endif
        }
    }
    var automaticallyDownloadsUpdates: Bool = false {
        didSet {
            #if canImport(Sparkle)
            updaterController?.updater.automaticallyDownloadsUpdates = automaticallyDownloadsUpdates
            #endif
        }
    }

    var isSupported: Bool {
        #if canImport(Sparkle)
        return true
        #else
        return false
        #endif
    }

    var currentVersionDescription: String {
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        let buildVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "v\(shortVersion) (\(buildVersion))"
    }

    #if canImport(Sparkle)
    private final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
        func feedURLString(for updater: SPUUpdater) -> String? {
            #if arch(x86_64)
            return "https://github.com/summer-521/DBX-Native/releases/latest/download/appcast-x86_64.xml"
            #else
            return nil
            #endif
        }
    }

    private var updaterDelegate: UpdaterDelegate?
    private var updaterController: SPUStandardUpdaterController?
    private var canCheckObservation: NSKeyValueObservation?
    #endif

    private init() {
        #if canImport(Sparkle)
        let delegate = UpdaterDelegate()
        self.updaterDelegate = delegate
        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: delegate,
            userDriverDelegate: nil
        )
        self.updaterController = controller
        self.canCheckForUpdates = controller.updater.canCheckForUpdates
        self.automaticallyChecksForUpdates = controller.updater.automaticallyChecksForUpdates
        self.automaticallyDownloadsUpdates = controller.updater.automaticallyDownloadsUpdates

        self.canCheckObservation = controller.updater.observe(
            \.canCheckForUpdates,
            options: [.new]
        ) { [weak self] updater, _ in
            let allowed = updater.canCheckForUpdates
            Task { @MainActor [weak self] in
                self?.canCheckForUpdates = allowed
            }
        }
        #endif
    }

    func checkForUpdates() {
        #if canImport(Sparkle)
        updaterController?.checkForUpdates(nil)
        #endif
    }
}

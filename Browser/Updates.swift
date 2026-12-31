import Foundation
import Observation
import Sparkle

/// Whether this build can verify and install updates with Sparkle.
enum UpdateFeature {
    /// What project.yml ships with until the real key is set. See RELEASING.md.
    static let publicKeyPlaceholder = "REPLACE_WITH_SPARKLE_PUBLIC_ED_KEY"

    static func isEnabled(info: [String: Any]?) -> Bool {
        guard let info,
              let feed = (info["SUFeedURL"] as? String).flatMap(URL.init(string:)), feed.scheme == "https",
              let key = info["SUPublicEDKey"] as? String, key != publicKeyPlaceholder,
              // An Ed25519 public key is 32 bytes.
              Data(base64Encoded: key)?.count == 32 else { return false }
        return true
    }
}

/// Checks for, downloads, and installs updates with Sparkle, from the appcast published with each GitHub release.
@MainActor
@Observable
final class AppUpdater {
    static let shared = AppUpdater()

    let isAvailable: Bool
    private(set) var canCheckForUpdates = false
    var checksAutomatically = false {
        didSet {
            controller?.updater.automaticallyChecksForUpdates = checksAutomatically
        }
    }
    var downloadsAutomatically = false {
        didSet {
            controller?.updater.automaticallyDownloadsUpdates = downloadsAutomatically
        }
    }

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observation: NSKeyValueObservation?

    init(bundle: Bundle = .main) {
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        isAvailable = !isRunningTests && UpdateFeature.isEnabled(info: bundle.infoDictionary)
        guard isAvailable else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil,
                                                      userDriverDelegate: nil)
        self.controller = controller
        checksAutomatically = controller.updater.automaticallyChecksForUpdates
        downloadsAutomatically = controller.updater.automaticallyDownloadsUpdates
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            MainActor.assumeIsolated { self?.canCheckForUpdates = updater.canCheckForUpdates }
        }
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }
}

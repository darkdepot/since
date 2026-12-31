import Foundation
import Observation
import Sparkle
import SwiftUI
import SinceKit

/// Owns Sparkle's standard updater controller when a Release build provides both a valid
/// HTTPS feed URL and Ed25519 public key.
@MainActor @Observable final class AppUpdater: NSObject, SPUUpdaterDelegate {
    private(set) var canCheckForUpdates = false

    @ObservationIgnored private let relaunchCoordinator: AppUpdateRelaunchCoordinator
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?

    var isEnabled: Bool { controller != nil }

    init(
        configuration: AppUpdateConfiguration?,
        relaunchCoordinator: AppUpdateRelaunchCoordinator
    ) {
        self.relaunchCoordinator = relaunchCoordinator
        super.init()
        guard configuration != nil else { return }
        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        self.controller = controller
        canCheckForUpdates = controller.updater.canCheckForUpdates
        canCheckObservation = controller.updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] updater, _ in
            Task { @MainActor [weak self, weak updater] in
                guard let self, let updater else { return }
                self.canCheckForUpdates = updater.canCheckForUpdates
            }
        }
    }

    convenience init(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        relaunchCoordinator: AppUpdateRelaunchCoordinator
    ) {
        #if DEBUG
        let isDebug = true
        #else
        let isDebug = false
        #endif
        let configuration = AppUpdateConfiguration.resolve(
            infoDictionary: bundle.infoDictionary,
            isDebug: isDebug,
            isUnitTesting: environment[AppIdentity.unitTestingEnvironmentKey] == "1"
        )
        self.init(configuration: configuration, relaunchCoordinator: relaunchCoordinator)
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    // MARK: SPUUpdaterDelegate

    func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        relaunchCoordinator.shouldPostponeRelaunch(untilInvoking: installHandler)
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        relaunchCoordinator.updateCycleFinished()
    }

    func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: (any Error)?
    ) {
        relaunchCoordinator.updateCycleFinished()
    }
}

struct AppUpdateCommands: Commands {
    let updater: AppUpdater

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                updater.checkForUpdates()
            }
            .disabled(!updater.canCheckForUpdates)
        }
    }
}

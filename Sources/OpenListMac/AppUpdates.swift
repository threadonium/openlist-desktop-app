import Combine
import Foundation
import Sparkle

@MainActor
final class AppUpdates: ObservableObject {
    @Published private(set) var automatic = false
    @Published private(set) var canCheck = false
    @Published private(set) var checking = false
    @Published private(set) var error: String?
    private let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
    private var observations: Set<AnyCancellable> = []

    var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    func start() {
        let updater = controller.updater
        do { try updater.start() }
        catch { self.error = error.localizedDescription; return }

        updater.publisher(for: \.automaticallyChecksForUpdates)
            .combineLatest(updater.publisher(for: \.automaticallyDownloadsUpdates))
            .sink { [weak self] checks, downloads in self?.automatic = checks && downloads }
            .store(in: &observations)
        updater.publisher(for: \.canCheckForUpdates)
            .sink { [weak self] allowed in self?.canCheck = allowed }
            .store(in: &observations)
        updater.publisher(for: \.sessionInProgress)
            .sink { [weak self] active in self?.checking = active }
            .store(in: &observations)
        if updater.automaticallyChecksForUpdates { updater.checkForUpdatesInBackground() }
    }

    func setAutomatic(_ enabled: Bool) {
        let updater = controller.updater
        updater.automaticallyChecksForUpdates = enabled
        updater.automaticallyDownloadsUpdates = enabled
    }

    func check() {
        controller.checkForUpdates(nil)
    }
}

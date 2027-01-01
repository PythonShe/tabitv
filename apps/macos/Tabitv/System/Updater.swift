import AppKit
import Sparkle

/// Updates through Sparkle. There is none in a build without a feed.
@MainActor
final class Updater {
    private let controller: SPUStandardUpdaterController
    let reminder: UpdateReminder

    init?(isWatching: @escaping () -> Bool) {
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String, !feed.isEmpty else { return nil }
        let reminder = UpdateReminder(isWatching: isWatching)
        self.reminder = reminder
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: reminder)
        reminder.present = { [controller] in controller.checkForUpdates(nil) }
    }

    /// Its properties can be bound to; Sparkle keeps them in the defaults.
    var settings: SPUUpdater { controller.updater }

    func start() {
        reminder.launched = .now
        controller.startUpdater()
    }

    /// The controller also turns the item off while it cannot check.
    func connect(_ item: NSMenuItem) {
        item.target = controller
        item.action = #selector(SPUStandardUpdaterController.checkForUpdates(_:))
    }
}

/// Keeps an update that Sparkle found by itself away from a playing picture.
/// Sparkle takes some minutes without input for an empty chair, which is how
/// people watch television. The update waits for a pause or the end, except
/// right after launch, when nobody is deep in anything.
@MainActor
final class UpdateReminder: NSObject, @MainActor SPUStandardUserDriverDelegate {
    private let isWatching: () -> Bool
    private let isActive: () -> Bool
    private var isWaiting = false
    var launched: ContinuousClock.Instant?
    var present: () -> Void = {}

    init(isWatching: @escaping () -> Bool, isActive: @escaping () -> Bool = { NSApp.isActive }) {
        self.isWatching = isWatching
        self.isActive = isActive
    }

    /// Called when the playback or the app changes. Showing the update brings
    /// the app to the front, so it waits for the app to be there.
    func offer() {
        guard isWaiting, !isWatching(), isActive() else { return }
        isWaiting = false
        present()
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_: SUAppcastItem, andInImmediateFocus isImmediate: Bool) -> Bool {
        !isWatching() || isImmediate && launched.map { .now - $0 < .seconds(5) } == true
    }

    func standardUserDriverWillHandleShowingUpdate(_ isHandled: Bool, forUpdate _: SUAppcastItem, state _: SPUUserUpdateState) {
        if !isHandled { hold() }
    }

    func hold() {
        isWaiting = true
        // It may have been paused since Sparkle asked.
        offer()
    }

    /// Seen through the menu, or gone.
    func standardUserDriverDidReceiveUserAttention(forUpdate _: SUAppcastItem) { isWaiting = false }
    func standardUserDriverWillFinishUpdateSession() { isWaiting = false }
}

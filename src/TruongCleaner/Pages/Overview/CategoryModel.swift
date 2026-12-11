import CleanerScanner
import Foundation
import Observation

/// Holds the one category measurement that the Overview and System Data pages share.
///
/// The walk runs off the main actor. It keeps going when the user switches pages, and the user can
/// stop it. A stopped measurement is thrown away, so the pages never show half a measurement as final.
@Observable @MainActor
final class CategoryModel {
    /// A measurement that finished less than this long ago is not repeated unless the user asks.
    static let minimumRefreshInterval: Duration = .seconds(600)

    /// The last finished measurement. Stays on screen while a new one runs.
    private(set) var totals: CategoryTotals?
    /// True while a measurement runs.
    private(set) var isMeasuring = false

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lastFinished: ContinuousClock.Instant?
    /// Set when the measurement that is running began before the change that made sizes stale.
    @ObservationIgnored private var staleSinceStart = false
    /// The user stopped a measurement; out-of-date sizes are not measured again on their own until
    /// the next change makes them stale.
    @ObservationIgnored private var stoppedByUser = false

    /// True when sizes are on screen but something changed since they were measured: a clean, Empty
    /// Trash, or new Full Disk Access.
    var isStale: Bool {
        totals != nil && lastFinished == nil
    }

    /// Out of date and the user has not stopped a measurement since: the Overview measures again.
    var shouldMeasureAgain: Bool {
        isStale && !stoppedByUser
    }

    /// Marks the last measurement as out of date. Its sizes stay on screen, and the next
    /// `start(force: false)` measures again instead of waiting out the ten minutes.
    func markStale() {
        lastFinished = nil
        stoppedByUser = false
        if isMeasuring { staleSinceStart = true }
    }

    /// Starts a measurement unless one is running or the last one is under ten minutes old.
    func startIfNeeded() {
        start(force: false)
    }

    /// Starts a measurement. `force` skips the ten-minute rule; use it when the user asked for a new scan.
    /// Does nothing while a measurement is already running.
    func start(force: Bool) {
        guard !isMeasuring else { return }
        if !force, totals != nil, let lastFinished, lastFinished.duration(to: .now) < Self.minimumRefreshInterval {
            return
        }
        isMeasuring = true
        staleSinceStart = false
        let home = FileManager.default.homeDirectoryForCurrentUser
        task = Task { [weak self] in
            let result = await CategoryScanner.measure(home: home)
            self?.finish(result, cancelled: Task.isCancelled)
        }
    }

    /// Stops the running measurement and keeps the previous result, if any.
    func cancel() {
        if isMeasuring { stoppedByUser = true }
        task?.cancel()
    }

    private func finish(_ result: CategoryTotals, cancelled: Bool) {
        isMeasuring = false
        task = nil
        guard !cancelled else { return }
        totals = result
        // A measurement that began before a clean shows its sizes but stays out of date.
        lastFinished = staleSinceStart ? nil : .now
    }
}

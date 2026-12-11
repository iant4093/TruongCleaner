import CleanerCore
import CleanerScanner
import Foundation
import Observation

/// Measures what macOS lumps into "System Data" and holds the rows the page shows.
///
/// Everything here only reads. The scan, the probes and the `tmutil` and `simctl` calls run off the main actor.
@Observable @MainActor
final class SystemDataModel {
    /// A load that finished less than this long ago is not repeated when the page reappears.
    static let minimumRefreshInterval: Duration = .seconds(300)

    /// The category measurement that the Unexplained number subtracts. Shared with the Overview page.
    let categories: CategoryModel

    /// The answers of the last finished load. Stays on screen while a new load runs.
    private var loadedInputs: SystemDataInputs?

    init(categories: CategoryModel) {
        self.categories = categories
    }

    /// The last finished load, combined with the category measurement as it stands now.
    /// Stays on screen while a new load runs. Rebuilt on each read; the work is a few dozen rows.
    var report: SystemDataReport? {
        guard var inputs = loadedInputs else { return nil }
        inputs.categories = categories.totals
        inputs.isMeasuringCategories = categories.isMeasuring
        return SystemDataBuilder.build(inputs)
    }
    /// True while a load runs.
    private(set) var isLoading = false
    /// Set when no scan could run. Cleared by the next load.
    private(set) var failure: String?

    /// True when Full Disk Access was granted after the numbers on screen were measured (REQ-PERM-03).
    /// The page offers a new scan; it never starts one by itself.
    private(set) var accessChangedSinceLoad = false

    @ObservationIgnored private var lastLoad: ContinuousClock.Instant?

    /// Loads unless a recent load already exists. Call when the page appears.
    ///
    /// Category sizes marked out of date (after a clean, for example) count as no recent load.
    func loadIfNeeded(settings: SettingsStore) async {
        if loadedInputs != nil, let lastLoad, lastLoad.duration(to: .now) < Self.minimumRefreshInterval,
           !categories.isStale {
            return
        }
        await refresh(settings: settings, forceCategories: false)
    }

    /// Marks the numbers on screen as measured before Full Disk Access was granted.
    ///
    /// Does nothing when nothing has been measured yet, because the next load already sees the new access.
    func noteAccessGranted() {
        if loadedInputs != nil || isLoading { accessChangedSinceLoad = true }
    }

    /// Measures everything again and replaces ``report``.
    ///
    /// A load that is cancelled (the user left the page) changes nothing, so the next appearance loads again.
    /// - Parameter forceCategories: Measure the categories again even if the last measurement is under ten
    ///   minutes old. True when the user asked for the scan; false for the automatic load on appearance.
    func refresh(settings: SettingsStore, forceCategories: Bool = true) async {
        guard !isLoading else { return }
        isLoading = true
        accessChangedSinceLoad = false
        defer { isLoading = false }
        categories.start(force: forceCategories)

        // Unknown means keep: an exclusions file we cannot read means we do not scan.
        guard let exclusions = await settings.loadedExclusions() else {
            failure = "TruongCleaner could not read your exclusions, so it did not scan. "
                + "Open Settings > Exclusions to start a new list."
            return
        }
        failure = nil

        let infoRules = settings.enabledRules.filter { $0.tier == .info }
        let measured = infoRules.filter { if case .measureOnly = $0.match { true } else { false } }
        let request = ScanRequest(
            rules: measured,
            environment: CleanerCore.Environment(home: FileManager.default.homeDirectoryForCurrentUser),
            userExclusions: exclusions
        )

        async let results = Self.measure(request)
        async let volume = VolumeInfo.current()
        async let snapshots = Snapshots.list()
        async let runtimes = Self.readRuntimes()
        async let swap = Self.readSwap()
        let inputs = await SystemDataInputs(
            rules: infoRules,
            results: results,
            volume: volume,
            snapshots: snapshots,
            swap: swap,
            runtimes: runtimes
        )
        guard !Task.isCancelled else { return }

        loadedInputs = inputs
        lastLoad = .now
    }

    /// Runs the scan and keeps each rule's result by ID. Rules that did not finish have no entry.
    @concurrent
    private static func measure(_ request: ScanRequest) async -> [String: RuleResult] {
        guard !request.rules.isEmpty else { return [:] }
        var results: [String: RuleResult] = [:]
        for await event in await ScanEngine().scan(request) {
            if case .ruleFinished(let result) = event { results[result.ruleID] = result }
        }
        return results
    }

    /// Lists simulator runtimes, but only on a Mac that has them. Without the developer tools, running
    /// `xcrun` makes macOS offer to install them, so it is not run at all.
    @concurrent
    private static func readRuntimes() async -> Result<[SimulatorRuntime], ProbeError> {
        guard FileManager.default.fileExists(atPath: "/Library/Developer/CoreSimulator") else {
            return .failure(.toolMissing("xcrun"))
        }
        return await Simulators.runtimes()
    }

    @concurrent
    private static func readSwap() async -> SwapUsage? {
        SwapProbe.current()
    }
}

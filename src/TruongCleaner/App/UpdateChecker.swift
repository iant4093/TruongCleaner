import AppKit
import CleanerActions
import Foundation
import Observation
import os

/// A published build, read from the GitHub Releases API.
nonisolated struct ReleaseInfo: Equatable, Sendable {
    /// Build number inside the tag: `build-N` and `v1.0.N` both give N.
    let tagNumber: Int
    /// Release title.
    let name: String
    /// Page of the release on github.com.
    let pageURL: URL
    /// The files an in-app update downloads, or `nil` when the release lacks the ZIP or the
    /// checksum list, or an address is not on the allow-list (`UpdateURLPolicy`). The signature
    /// inside may be `nil`: the release is then shown but cannot be installed here.
    let assets: UpdateAssets?

    /// Offset between a tag number and `CFBundleVersion` (CI adds it to the run number).
    static let bundleVersionOffset = 1000

    /// The number the running app would report as `CFBundleVersion` for this release.
    var buildNumber: Int { tagNumber + Self.bundleVersionOffset }
}

/// Reads the GitHub releases JSON. Pure, so it needs no network to check.
nonisolated enum ReleaseParser {
    private nonisolated struct Payload: Decodable {
        let tag_name: String
        let name: String?
        let html_url: String
        let assets: [Asset]?
        let draft: Bool?
        let prerelease: Bool?
    }

    /// One entry of the release list. An entry that does not decode is kept as `nil`, so one odd
    /// release does not hide the others.
    private nonisolated struct ListEntry: Decodable {
        let payload: Payload?

        init(from decoder: any Decoder) throws {
            payload = try? Payload(from: decoder)
        }
    }

    private nonisolated struct Asset: Decodable {
        let name: String
        let browser_download_url: String
    }

    /// Reads the release list (`/releases`). Drafts, prereleases, entries whose tag is not `build-N` or `vX.Y.N`
    /// and entries whose page is not an https github.com URL (the app only ever opens that) are left
    /// out. Returns `nil` only when the JSON is not a list at all.
    static func parseList(_ data: Data) -> [ReleaseInfo]? {
        guard let entries = try? JSONDecoder().decode([ListEntry].self, from: data) else { return nil }
        return entries.compactMap { entry in
            guard let payload = entry.payload, payload.draft != true, payload.prerelease != true else { return nil }
            return release(from: payload)
        }
    }

    /// Among the releases newer than the running app, the newest one with a signature; when none
    /// newer is signed, the newest newer one (shown as "not signed yet"). `nil` when none is newer.
    static func best(of releases: [ReleaseInfo], newerThan runningBundleVersion: String?) -> ReleaseInfo? {
        let newer = releases
            .filter { isNewer($0, than: runningBundleVersion) }
            .sorted { $0.tagNumber > $1.tagNumber }
        return newer.first(where: { $0.assets?.signature != nil }) ?? newer.first
    }

    /// The build number in a release tag: `build-N` (older releases) or `vMAJOR.MINOR.N`, where the
    /// last number is the build. `nil` for any other tag.
    static func tagNumber(_ tag: String) -> Int? {
        if tag.hasPrefix("build-") {
            return Int(tag.dropFirst("build-".count))
        }
        guard tag.hasPrefix("v") else { return nil }
        let parts = tag.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
        let isDigits = { (part: Substring) in !part.isEmpty && part.allSatisfy { ("0"..."9").contains($0) } }
        guard parts.count == 3, parts.allSatisfy(isDigits) else { return nil }
        return Int(parts[2])
    }

    private static func release(from payload: Payload) -> ReleaseInfo? {
        guard let number = tagNumber(payload.tag_name),
              number >= 0,
              let url = URL(string: payload.html_url),
              url.scheme == "https",
              url.host() == "github.com"
        else { return nil }
        let name = payload.name.flatMap { $0.isEmpty ? nil : $0 } ?? payload.tag_name
        return ReleaseInfo(tagNumber: number, name: name, pageURL: url, assets: updateAssets(in: payload.assets ?? []))
    }

    /// `TruongCleaner.zip` and `SHA256SUMS` (each exactly once, with an allowed address) and the
    /// optional `SHA256SUMS.sig`. The rules live in `UpdateAssets.select(from:)`.
    private static func updateAssets(in assets: [Asset]) -> UpdateAssets? {
        UpdateAssets.select(from: assets.map { (name: $0.name, address: $0.browser_download_url) })
    }

    /// True when the release is newer than the running `CFBundleVersion`. An unreadable running
    /// version counts as "not newer": unknown means no banner.
    static func isNewer(_ release: ReleaseInfo, than runningBundleVersion: String?) -> Bool {
        guard let runningBundleVersion, let running = Int(runningBundleVersion) else { return false }
        return release.buildNumber > running
    }
}

/// Asks GitHub once a day (hourly while the newest build waits for its signature) whether a newer
/// build exists. The only network request in the app
/// (REQ-DIST-05).
@Observable @MainActor
final class UpdateChecker {
    /// Where an in-app update is.
    enum InstallState: Equatable {
        case idle
        /// Downloading; the value is the fraction received.
        case downloading(Double)
        /// Unpacking and checking the download.
        case verifying
        /// Verified; about to be swapped in.
        case ready
        /// Swapping the app and relaunching.
        case installing
        /// Stopped; nothing was installed. Holds the message for the user.
        case failed(String)
    }

    /// Result of the last manual check, for the Settings page.
    enum ManualResult: Equatable {
        case upToDate
        case available(Int)
        case failed
    }

    /// The newest releases. CI publishes every build unsigned and the owner signs it later, so the
    /// app looks past the newest build for a signed one instead of reading only the latest.
    static let endpoint = URL(string: "https://api.github.com/repos/iant4093/TruongCleaner/releases?per_page=15")
    static let installCommand =
        "curl -fsSL https://github.com/iant4093/TruongCleaner/releases/latest/download/install.sh | sh"
    static let minimumInterval: TimeInterval = 24 * 60 * 60
    /// Between checks while the newest build found has no signature yet.
    static let unsignedInterval: TimeInterval = 60 * 60
    static let lastCheckedKey = "updateLastChecked"
    static let waitingForSignatureKey = "updateWaitingForSignature"
    static let dismissedBuildKey = "updateDismissedBuild"

    private nonisolated static let log = Logger(subsystem: "com.iant4093.TruongCleaner", category: "updates")

    /// A newer release the user has not dismissed, or `nil`.
    var available: ReleaseInfo? {
        guard let latest, latest.buildNumber > dismissedBuild else { return nil }
        return latest
    }

    /// The newest release found, newer than the running app, even if the banner was dismissed.
    private(set) var latest: ReleaseInfo?

    /// When the last check finished, successful or not.
    private(set) var lastChecked: Date?
    /// True while a request is running.
    private(set) var isChecking = false
    /// Outcome of the last user-started check; `nil` before one runs.
    private(set) var manualResult: ManualResult?

    /// Progress of the in-app update.
    private(set) var installState: InstallState = .idle

    /// Why the running app cannot replace itself where it is, read off the main actor when a release is found.
    private var locationBlocker: UpdateError?
    private var dismissedBuild: Int
    /// True when the last check found a newer build that is not signed yet. Kept across launches so
    /// the shorter interval still applies after a restart.
    private var waitingForSignature: Bool
    private var installTask: Task<Void, Never>?

    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let runningVersion: String?
    @ObservationIgnored private let installService = UpdateInstallService()

    /// Whether a clean, put-back, uninstall, empty-trash or owner command is running. An update
    /// restarts the app, which would cut that work off, so Install Update waits. `AppModel` sets it.
    @ObservationIgnored var isBusy: @MainActor () -> Bool = { false }
    /// Check Now was pressed while an automatic check was running; that check reports its result.
    @ObservationIgnored private var manualWaiting = false

    /// What the automatic install is doing, for the line under its toggle; `nil` when there is
    /// nothing to say.
    private(set) var autoStatus: String?
    /// No keyboard or mouse input for this long before an update installs by itself.
    static let quietFor: TimeInterval = 10 * 60
    /// A build whose automatic install failed is tried again after this long.
    static let retryAfterFailure: TimeInterval = 6 * 60 * 60
    static let autoFailedBuildKey = "updateAutoFailedBuild"
    static let autoFailedAtKey = "updateAutoFailedAt"
    @ObservationIgnored private var autoTask: Task<Void, Never>?
    @ObservationIgnored private var autoSleep: Task<Void, Never>?
    /// True while the running install was started by the automatic schedule.
    @ObservationIgnored private var autoInstalling = false

    /// Shown when Install Update is blocked, and when an update stops because work started meanwhile.
    static let busyMessage = "Wait for the clean to finish, then install the update."

    init(
        settings: SettingsStore,
        defaults: UserDefaults = .standard,
        runningVersion: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    ) {
        self.settings = settings
        self.defaults = defaults
        self.runningVersion = runningVersion
        self.lastChecked = defaults.object(forKey: Self.lastCheckedKey) as? Date
        self.dismissedBuild = defaults.integer(forKey: Self.dismissedBuildKey)
        self.waitingForSignature = defaults.bool(forKey: Self.waitingForSignatureKey)
    }

    /// Checks now when the toggle is on and the last check is older than 24 hours (one hour while
    /// the newest build found waits for its signature).
    func checkIfDue() async {
        guard settings.checksForUpdatesAutomatically else { return }
        let interval = waitingForSignature ? Self.unsignedInterval : Self.minimumInterval
        if let lastChecked, Date.now.timeIntervalSince(lastChecked) < interval,
           lastChecked <= Date.now { return }
        await check(manual: false)
    }

    /// Checks now, because the user pressed "Check Now".
    func checkNow() async {
        await check(manual: true)
    }

    /// Hides the banner until a newer build is published.
    func dismiss() {
        guard let latest else { return }
        dismissedBuild = latest.buildNumber
        defaults.set(dismissedBuild, forKey: Self.dismissedBuildKey)
    }

    // MARK: In-app update

    /// "Version 1.0 (build 1001)" for the running app.
    static var versionText: String {
        let info = Bundle.main
        let version = info.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = info.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "Version \(version) (build \(build))"
    }

    /// Shown when no newer release has a signature file yet.
    static let unsignedMessage = "Not signed yet. Check again later."

    /// True when the release found has its update files but no `SHA256SUMS.sig` (no newer release
    /// is signed yet). The app only installs signed updates, so Install Update is hidden until a
    /// signature is published.
    var latestIsUnsigned: Bool {
        guard let assets = latest?.assets else { return false }
        return assets.signature == nil
    }

    /// Why the update cannot be installed from inside the app, or `nil` when it can.
    /// Plain words for the Settings page and the banner.
    var installBlocker: String? {
        guard let release = latest else { return "There is no newer build." }
        guard release.assets != nil else { return "This release has no update file the app can install." }
        if latestIsUnsigned { return Self.unsignedMessage }
        if isBusy() { return Self.busyMessage }
        guard UpdateIdentity.current() != nil else { return "This copy of TruongCleaner cannot read its own version." }
        switch locationBlocker {
        case nil: return nil
        case .notWritable?: return "The folder that holds TruongCleaner is not writable. Use Terminal instead."
        case _?: return "Move TruongCleaner to the Applications folder to update it here, or use Terminal."
        }
    }

    /// True when Install Update can be pressed.
    var canInstall: Bool {
        guard installBlocker == nil else { return false }
        switch installState {
        case .idle, .failed: return true
        case .downloading, .verifying, .ready, .installing: return false
        }
    }

    /// True while a download or install is running.
    var isInstalling: Bool {
        switch installState {
        case .downloading, .verifying, .ready, .installing: true
        case .idle, .failed: false
        }
    }

    /// True while the download can still be cancelled.
    var canCancelInstall: Bool {
        switch installState {
        case .downloading, .verifying: true
        case .idle, .ready, .installing, .failed: false
        }
    }

    /// Downloads, checks and installs the newest build, then reopens the app.
    /// Nothing is installed unless every check passes; a failure leaves this version in place.
    func install() {
        guard canInstall, installTask == nil, let assets = latest?.assets,
              let identity = UpdateIdentity.current()
        else { return }
        installState = .downloading(0)
        installTask = Task { [weak self] in
            await self?.runInstall(assets: assets, identity: identity)
            self?.installTask = nil
        }
    }

    /// Stops a download in progress. No effect once the swap has begun.
    func cancelInstall() {
        guard canCancelInstall else { return }
        installTask?.cancel()
    }

    /// Removes what an earlier update left behind: the old app (to the Trash) and stale temporary
    /// folders. Runs once at launch, off the main actor.
    @concurrent
    static func removeLeftovers() async {
        guard let identifier = Bundle.main.bundleIdentifier else { return }
        let appFolder = Bundle.main.bundleURL.deletingLastPathComponent()
        let report = await UpdateCleanup().removeLeftovers(in: appFolder, bundleIdentifier: identifier)
        if !report.trashedBundles.isEmpty || !report.removedFolders.isEmpty {
            log.info(
                "Update cleanup: \(report.trashedBundles.count) old app(s) trashed, \(report.removedFolders.count) folder(s) removed")
        }
    }

    // MARK: Automatic install

    /// Starts the automatic install schedule once, at launch. It only sleeps between looks, and
    /// does nothing while the toggle is off. Debug builds never install by themselves.
    func startAutomaticUpdates() {
        #if DEBUG
            return
        #else
            guard autoTask == nil else { return }
            autoTask = Task { [weak self] in
                // Launch work goes first.
                await self?.sleepAutomatic(3 * 60)
                while !Task.isCancelled {
                    guard let self else { return }
                    let wait = await self.automaticStep()
                    await self.sleepAutomatic(wait)
                }
            }
        #endif
    }

    /// Looks again now, for example right after the toggle is turned on.
    func wakeAutomaticUpdates() {
        autoSleep?.cancel()
    }

    private func sleepAutomatic(_ seconds: TimeInterval) async {
        let sleeper = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
        autoSleep = sleeper
        await sleeper.value
        autoSleep = nil
    }

    /// One look. Installs the newest signed build when nothing is running and nobody has used the
    /// Mac for ``quietFor``; returns how long to wait before the next look.
    private func automaticStep() async -> TimeInterval {
        guard settings.installsUpdatesAutomatically, settings.checksForUpdatesAutomatically else {
            autoStatus = nil
            return 60 * 60
        }
        await checkIfDue()
        guard let release = latest, release.assets != nil, !latestIsUnsigned else {
            autoStatus = latest == nil ? "Up to date." : nil
            return 60 * 60
        }
        let build = "Build \(release.buildNumber)"
        if let retryIn = failureRetryDelay(for: release.buildNumber) {
            if autoStatus == nil { autoStatus = "\(build) didn't install. It tries again in a few hours." }
            return max(retryIn, 60)
        }
        if isInstalling { return 10 * 60 }
        if isBusy() {
            autoStatus = "\(build) is ready. Waiting for the clean to finish."
            return 5 * 60
        }
        if let blocker = installBlocker {
            // The app cannot replace itself where it is; nothing changes that by waiting.
            autoStatus = "\(build) can't install by itself: \(blocker)"
            return 6 * 60 * 60
        }
        let idle = Self.secondsSinceLastInput()
        if idle < Self.quietFor {
            autoStatus = "\(build) is ready. Waiting until you have been away for 10 minutes."
            return min(max(Self.quietFor - idle + 5, 60), 15 * 60)
        }

        autoStatus = "Installing \(build)…"
        autoInstalling = true
        defer { autoInstalling = false }
        install()
        await installTask?.value
        switch installState {
        case .failed(let message) where message == Self.busyMessage:
            // A clean started during the download: wait for the next quiet moment.
            installState = .idle
            autoStatus = "\(build) is ready. Waiting for the clean to finish."
            return 10 * 60
        case .failed(let message):
            defaults.set(release.buildNumber, forKey: Self.autoFailedBuildKey)
            defaults.set(Date.now, forKey: Self.autoFailedAtKey)
            autoStatus = "\(build) didn't install (\(message)). It tries again in a few hours."
            return Self.retryAfterFailure
        default:
            autoStatus = nil
            return 60 * 60
        }
    }

    /// How long until a build whose automatic install failed may be tried again, or `nil`.
    private func failureRetryDelay(for build: Int) -> TimeInterval? {
        guard defaults.integer(forKey: Self.autoFailedBuildKey) == build,
              let failedAt = defaults.object(forKey: Self.autoFailedAtKey) as? Date
        else { return nil }
        let remaining = Self.retryAfterFailure - Date.now.timeIntervalSince(failedAt)
        return remaining > 0 ? remaining : nil
    }

    /// Seconds since the last keyboard, mouse or trackpad input in this login session.
    private nonisolated static func secondsSinceLastInput() -> TimeInterval {
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    // MARK: Private

    /// `stat` and `access` on the app's folder, off the main actor.
    @concurrent
    private static func readLocationBlocker() async -> UpdateError? {
        UpdateInstallService().blocker(for: Bundle.main.bundleURL)
    }

    private func runInstall(assets: UpdateAssets, identity: UpdateIdentity) async {
        let running = Bundle.main.bundleURL
        let service = installService
        do {
            let prepared = try await service.prepare(assets, identity: identity) { [weak self] stage in
                Task { @MainActor in self?.apply(stage) }
            }
            if Task.isCancelled {
                await service.discard(prepared)
                throw UpdateError.cancelled
            }
            // Work may have started during the download. Check again right before the swap.
            if isBusy() {
                await service.discard(prepared)
                installState = .failed(Self.busyMessage)
                return
            }
            installState = .ready
            installState = .installing
            _ = try await service.install(prepared, replacing: running)
        } catch UpdateError.cancelled, is CancellationError {
            installState = .idle
            return
        } catch {
            Self.log.info("Update failed: \(error.localizedDescription, privacy: .public)")
            installState = .failed((error as? UpdateError)?.errorDescription ?? error.localizedDescription)
            return
        }
        await relaunch(at: running)
    }

    private func apply(_ stage: UpdateStage) {
        switch (installState, stage) {
        case (.downloading, .downloading(let fraction)): installState = .downloading(fraction)
        case (.downloading, .verifying): installState = .verifying
        default: break
        }
    }

    /// Opens the new copy as a second instance, then quits this one.
    private func relaunch(at url: URL) async {
        // The swap is done. If work started since, do not cut it off: the user restarts later.
        if isBusy() {
            installState = .failed(
                "TruongCleaner was updated. Quit it and open it again when the current clean has finished.")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        // After an automatic install the new copy opens behind what the user is doing.
        configuration.activates = !autoInstalling
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            NSApp.terminate(nil)
        } catch {
            Self.log.info("Relaunch failed: \(error.localizedDescription, privacy: .public)")
            installState = .failed("TruongCleaner was updated, but could not reopen itself. Quit it and open it again.")
        }
    }

    private func check(manual requested: Bool) async {
        guard let endpoint = Self.endpoint else { return }
        if requested { manualResult = nil }
        guard !isChecking else {
            if requested { manualWaiting = true }
            return
        }
        isChecking = true
        defer {
            isChecking = false
            manualWaiting = false
        }

        let releases = await Self.fetchReleases(endpoint)
        // A cancelled request says nothing about GitHub, so it does not count as an attempt.
        guard !Task.isCancelled else { return }
        let manual = requested || manualWaiting
        // The attempt counts toward the daily limit even when it failed.
        let now = Date.now
        lastChecked = now
        defaults.set(now, forKey: Self.lastCheckedKey)

        guard let releases else {
            if manual { manualResult = .failed }
            return
        }
        if let release = ReleaseParser.best(of: releases, newerThan: runningVersion) {
            locationBlocker = await Self.readLocationBlocker()
            latest = release
            if manual { manualResult = .available(release.buildNumber) }
        } else {
            latest = nil
            if manual { manualResult = .upToDate }
        }
        waitingForSignature = latestIsUnsigned
        defaults.set(waitingForSignature, forKey: Self.waitingForSignatureKey)
    }

    /// One GET with an ephemeral session: no cookies, no cache, 10 s timeout. Returns `nil` on any failure.
    @concurrent
    private static func fetchReleases(_ endpoint: URL) async -> [ReleaseInfo]? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("TruongCleaner", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                log.info("Update check: unexpected response")
                return nil
            }
            guard let releases = ReleaseParser.parseList(data) else {
                log.info("Update check: could not read the releases")
                return nil
            }
            return releases
        } catch {
            log.info("Update check failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}

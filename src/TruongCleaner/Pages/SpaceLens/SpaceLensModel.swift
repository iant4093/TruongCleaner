import CleanerScanner
import Foundation
import Observation

/// Drives the Space Lens page: scans a folder, keeps results per folder for the session, and tracks the
/// breadcrumb as the user drills down. Nothing starts until the user asks.
@Observable @MainActor
final class SpaceLensModel {
    /// Live numbers shown while a scan runs.
    struct ScanStatus: Equatable {
        var files = 0
        var bytes: Int64 = 0
        var currentPath: String?
    }

    enum State {
        case idle
        case scanning(ScanStatus)
        case ready(LensTree)
        case failed(String)
    }

    /// Walk settings from the brief: three levels of totals, no largest-files list. Threads come from the
    /// process-wide budget (`SharedBudgetWalk`), shared with the other pages' scans. Only the largest files
    /// of each folder can be shown, so only those get a node: a folder with a million files stays cheap.
    private static let walkOptions = WalkOptions(
        totalsDepth: 3, topFilesCount: 0, fileNodesPerFolder: LensTree.maxChildren)
    /// Most scanned folders kept for the session. The least recently shown is dropped first.
    private static let cacheLimit = 16
    /// The Data volume, where everything users keep on "Macintosh HD" lives.
    private static let dataVolume = URL(filePath: "/System/Volumes/Data", directoryHint: .isDirectory)
    /// The startup disk's name as Finder shows it.
    private static let diskName: String =
        (try? URL(filePath: "/").resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName)
        ?? "Macintosh HD"

    /// The folder the user chose. The breadcrumb starts here.
    private(set) var root: URL
    /// Folders from ``root`` down to the one on screen. Never empty.
    private(set) var path: [URL]
    private(set) var state: State = .idle

    @ObservationIgnored private var cache: [String: LensTree] = [:]
    /// Keys of ``cache``, least recently shown first.
    @ObservationIgnored private var cacheOrder: [String] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    init(root: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.root = root
        self.path = [root]
    }

    /// The folder on screen.
    var current: URL { path.last ?? root }

    /// True while a walk is running.
    var isScanning: Bool {
        if case .scanning = state { return true }
        return false
    }

    /// True when the center of the chart can go up one level.
    var canGoUp: Bool { path.count > 1 }

    /// Scans the current folder, or shows the cached result for it.
    func scan() {
        load(current)
    }

    /// Forgets every cached result and scans the current folder again.
    func rescan() {
        cache.removeAll()
        cacheOrder.removeAll()
        load(current)
    }

    /// Makes `url` the new root of the breadcrumb and scans it.
    func choose(_ url: URL) {
        let url = Self.scanRoot(for: url)
        root = url
        path = [url]
        load(url)
    }

    /// Opens a folder below the current one: it joins the breadcrumb and is scanned (or taken from the cache).
    /// A folder two or three levels down (an outer ring of the chart) brings the folders in between along, so
    /// Up goes back one level at a time.
    func explore(_ url: URL) {
        let base = current.standardizedFileURL.pathComponents
        let target = url.standardizedFileURL.pathComponents
        if target.count > base.count + 1, Array(target.prefix(base.count)) == base {
            var step = current
            for component in target[base.count..<(target.count - 1)] {
                step = step.appending(path: component, directoryHint: .isDirectory)
                path.append(step)
            }
        }
        path.append(url)
        load(url)
    }

    /// Goes up one level in the breadcrumb.
    func goUp() {
        guard canGoUp else { return }
        path.removeLast()
        load(current)
    }

    /// Jumps to a breadcrumb entry.
    func navigate(toBreadcrumb index: Int) {
        guard path.indices.contains(index), index != path.count - 1 else { return }
        path = Array(path.prefix(index + 1))
        load(current)
    }

    /// Stops a running scan and returns to the idle page.
    func cancel() {
        guard isScanning else { return }
        task?.cancel()
        task = nil
        generation += 1
        state = .idle
    }

    // MARK: Loading

    private func load(_ url: URL) {
        task?.cancel()
        generation += 1
        let token = generation
        if let cached = cache[Self.cacheKey(url)] {
            touchCache(Self.cacheKey(url))
            task = nil
            state = .ready(cached)
            return
        }
        state = .scanning(ScanStatus())
        // Called from a walker thread, at most ten times a second.
        let onProgress: @Sendable (WalkProgress) -> Void = { [weak self] progress in
            let update = ScanStatus(
                files: progress.files, bytes: progress.allocatedBytes, currentPath: progress.currentPath?.path)
            Task { @MainActor in self?.report(update, token: token) }
        }
        task = Task { [weak self] in
            do {
                let result = try await SharedBudgetWalk.walk(url, options: Self.walkOptions, progress: onProgress)
                // A cancelled walk returns what it had. That is never shown as a result.
                guard !Task.isCancelled, !result.partial else { return }
                let tree = await LensTree.build(from: result)
                guard !Task.isCancelled else { return }
                self?.finish(tree, for: url, token: token)
            } catch is CancellationError {
                // Stopped while waiting for a walker thread: nothing to show.
                return
            } catch let error as ScanError {
                self?.fail(error.userMessage, token: token)
            } catch {
                self?.fail("“\(Self.displayName(of: url))” could not be scanned.", token: token)
            }
        }
    }

    private func report(_ progress: ScanStatus, token: Int) {
        guard token == generation, case .scanning = state else { return }
        state = .scanning(progress)
    }

    private func finish(_ tree: LensTree, for url: URL, token: Int) {
        guard token == generation else { return }
        let key = Self.cacheKey(url)
        cache[key] = tree
        touchCache(key)
        while cacheOrder.count > Self.cacheLimit {
            cache[cacheOrder.removeFirst()] = nil
        }
        state = .ready(tree)
    }

    /// Marks a cached folder as the most recently shown.
    private func touchCache(_ key: String) {
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
    }

    private func fail(_ message: String, token: Int) {
        guard token == generation else { return }
        state = .failed(message)
    }

    private static func cacheKey(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    // MARK: The whole disk

    /// "Macintosh HD" (`/`) is the sealed System volume. Users, Applications, Library and the rest of what
    /// people keep on it live on the Data volume, reached from `/` through firmlinks that the walker skips as
    /// another volume. A chosen `/` is scanned as the Data volume instead.
    static func scanRoot(for url: URL) -> URL {
        guard url.standardizedFileURL.path == "/", FileManager.default.fileExists(atPath: dataVolume.path) else {
            return url
        }
        return dataVolume
    }

    /// The name shown for a folder: its own name, or the disk's name for the Data volume.
    static func displayName(of url: URL) -> String {
        if url.standardizedFileURL.path == dataVolume.standardizedFileURL.path { return diskName }
        let name = url.lastPathComponent
        return name.isEmpty ? "/" : name
    }

    /// The name of a scanned folder as the page shows it.
    static func displayName(of tree: LensTree) -> String {
        guard let url = tree.root.url else { return tree.root.name }
        return displayName(of: url)
    }
}

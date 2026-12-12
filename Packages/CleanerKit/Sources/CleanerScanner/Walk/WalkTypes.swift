import Foundation

/// Settings for one `BulkWalker.walk` call.
public struct WalkOptions: Sendable {
    /// Number of worker threads. Clamped to `1...min(6, activeProcessorCount)` when the walk starts.
    /// When the walk shares a thread budget with other walks, it starts with one thread and this is the
    /// most it may grow to.
    public var maxWorkers: Int
    /// Folder totals are kept for every entry at depth `0...totalsDepth` below the root (root = 0).
    /// Deeper entries are added into their nearest kept ancestor and are not kept individually.
    public var totalsDepth: Int
    /// Size of the largest-files list. 0 turns it off.
    public var topFilesCount: Int
    /// Stop after this long and return a partial result. `nil` means no limit.
    public var limit: Duration?
    /// Smallest time between two progress callbacks.
    public var progressInterval: Duration
    /// Folder names (compared without regard to ASCII case) that are totaled as one node.
    ///
    /// A folder with one of these names still gets its own node when it is within `totalsDepth`, and its
    /// whole subtree is still walked and counted in it. No node is kept for anything below it, except the
    /// direct children named in `pruneKeepNames`. Use it for build output such as `node_modules`, where a
    /// node per entry would use far more memory than the answer is worth.
    ///
    /// Names with non-ASCII characters are ignored: the walker compares bytes, and an unmatched name only
    /// means the folder is not pruned.
    public var pruneNames: Set<String>
    /// Names (compared without regard to ASCII case) of direct children of a pruned folder that keep
    /// their own node, so callers can see whether the folder holds them (for example `.git`).
    /// A child whose name has non-ASCII characters is always kept, because its name cannot be compared
    /// safely. Has no effect without `pruneNames`.
    public var pruneKeepNames: Set<String>
    /// Most files, symlinks and other non-folder entries of one folder that get their own node, largest
    /// first. The rest are added into the folder's node and counted in its ``NodeTotal/omittedChildren``.
    /// Folders always get their node. `nil` keeps every entry. Use it when only the largest entries of a
    /// folder are shown, so a folder with a million files does not cost a node per file.
    public var fileNodesPerFolder: Int?
    /// Shared thread budget of a scan. When set, the walk starts with one thread (the caller already holds
    /// it in the budget) and takes more, up to `maxWorkers`, while the budget has room.
    var budget: WorkerBudget?
    /// Folders to leave unopened because they cannot hold or be a match of a `.glob` rule.
    var descent: DescentFilter?

    /// Creates walk options.
    public init(
        maxWorkers: Int = min(6, ProcessInfo.processInfo.activeProcessorCount),
        totalsDepth: Int = 1,
        topFilesCount: Int = 0,
        limit: Duration? = nil,
        progressInterval: Duration = .milliseconds(100),
        pruneNames: Set<String> = [],
        pruneKeepNames: Set<String> = [],
        fileNodesPerFolder: Int? = nil
    ) {
        self.maxWorkers = maxWorkers
        self.totalsDepth = totalsDepth
        self.topFilesCount = topFilesCount
        self.limit = limit
        self.progressInterval = progressInterval
        self.pruneNames = pruneNames
        self.pruneKeepNames = pruneKeepNames
        self.fileNodesPerFolder = fileNodesPerFolder
    }
}

/// Identity of a file system entry: its `ATTR_CMN_FSID` and the file ID.
///
/// This is what `Finding.fsid`/`fileID` carry and what the safety gate reads again with `getattrlist`.
/// `ATTR_CMN_FSID` is the same on the System and Data volumes, so the walker never lets one walk cover both
/// (it compares `f_fsid` for that), and two entries of one walk cannot collide.
public struct EntryID: Sendable, Hashable {
    /// The volume's `fsid_t`, packed as `val[0] << 32 | val[1]`.
    public let fsid: UInt64
    /// The entry's file ID (inode number).
    public let fileID: UInt64

    /// Creates an entry ID.
    public init(fsid: UInt64, fileID: UInt64) {
        self.fsid = fsid
        self.fileID = fileID
    }
}

/// Totals for one kept folder or file.
///
/// Folder totals cover the whole subtree. A file or folder with several hard
/// links adds its bytes only to the first place the walk meets it, so which
/// folder holds those bytes can differ between runs. The root total is exact.
public struct NodeTotal: Sendable {
    /// What kind of entry this is.
    public enum Kind: Sendable, Hashable {
        case directory
        case file
        case symlink
        /// FIFO, socket, or device node.
        case other
    }

    /// Location of the entry.
    public let url: URL
    /// 0 for the root, 1 for its direct children, and so on.
    public let depth: Int
    /// Volume and file ID.
    public let id: EntryID
    /// Entry kind.
    public let kind: Kind
    /// File flags as returned by `ATTR_CMN_FLAGS` (the `st_flags` bits).
    public let flags: UInt32
    /// Allocated bytes on disk for the whole subtree.
    public var allocatedBytes: Int64
    /// Bytes that deleting this subtree alone would free (`ATTR_CMNEXT_PRIVATESIZE`).
    /// Clone-shared blocks are not counted. Equals `allocatedBytes` where macOS does not report it.
    public var privateBytes: Int64
    /// Number of files in the subtree (everything that is not a folder or a symlink; hard-link duplicates excluded).
    public var fileCount: Int
    /// Newest modification date of the entry itself or anything inside it, folders included.
    /// `nil` when no date could be read.
    public var newestModification: Date?
    /// Entries directly inside this folder that got no node of their own because of
    /// ``WalkOptions/fileNodesPerFolder``. Their sizes are in this node's totals. 0 for everything else.
    public var omittedChildren: Int

    /// Creates a node total.
    public init(
        url: URL, depth: Int, id: EntryID, kind: Kind, flags: UInt32,
        allocatedBytes: Int64, privateBytes: Int64, fileCount: Int, newestModification: Date?,
        omittedChildren: Int = 0
    ) {
        self.url = url
        self.depth = depth
        self.id = id
        self.kind = kind
        self.flags = flags
        self.allocatedBytes = allocatedBytes
        self.privateBytes = privateBytes
        self.fileCount = fileCount
        self.newestModification = newestModification
        self.omittedChildren = omittedChildren
    }
}

/// Everything a walk found.
public struct WalkResult: Sendable {
    /// The folder that was walked.
    public let root: URL
    /// Identity of the file system the walk stayed on (`f_fsid`, packed). Unlike `EntryID.fsid`, which is the
    /// value the safety gate re-reads, it tells the System volume from the Data volume.
    let volume: UInt64
    /// Kept totals, sorted by depth and then path. The root is first.
    public let nodes: [NodeTotal]
    /// The largest files by allocated size, largest first. Empty when `topFilesCount` is 0.
    public let topFiles: [NodeTotal]
    /// Files seen (everything that is not a folder or symlink), each hard-linked file once.
    public let files: Int
    /// Folders entered, root included.
    public let directories: Int
    /// Symbolic links seen. They are never followed and add no bytes.
    public let symlinks: Int
    /// Extra names of hard-linked files that were not counted again.
    public let hardLinkDuplicates: Int
    /// Entries skipped because they are on another volume.
    public let crossVolumeSkipped: Int
    /// Folders macOS would not open (`EPERM`/`EACCES`), sorted by path, at most 500. Their size is unknown, not zero.
    public let deniedDirectories: [URL]
    /// How many folders were denied, including those past the 500 listed.
    public let deniedCount: Int
    /// Errors other than permission (vanished entries, unreadable attributes, too many open files).
    public let otherErrors: Int
    /// Files for which macOS did not report a private size; their allocated size was used instead.
    public let privateSizeMissing: Int
    /// True when the walk was cancelled or hit its time limit before it finished.
    public let partial: Bool

    /// True when the totals may be too low: the walk was stopped, or it dropped entries or folders for a
    /// reason other than permission (`otherErrors`: a failed open or listing, an unreadable attribute).
    /// Permission errors are reported separately as `deniedDirectories`.
    var isIncomplete: Bool { partial || otherErrors > 0 }

    init(
        root: URL, volume: UInt64, nodes: [NodeTotal], topFiles: [NodeTotal], files: Int, directories: Int, symlinks: Int,
        hardLinkDuplicates: Int, crossVolumeSkipped: Int, deniedDirectories: [URL], deniedCount: Int,
        otherErrors: Int, privateSizeMissing: Int, partial: Bool
    ) {
        self.root = root
        self.volume = volume
        self.nodes = nodes
        self.topFiles = topFiles
        self.files = files
        self.directories = directories
        self.symlinks = symlinks
        self.hardLinkDuplicates = hardLinkDuplicates
        self.crossVolumeSkipped = crossVolumeSkipped
        self.deniedDirectories = deniedDirectories
        self.deniedCount = deniedCount
        self.otherErrors = otherErrors
        self.privateSizeMissing = privateSizeMissing
        self.partial = partial
    }
}

/// A progress snapshot passed to the callback of `BulkWalker.walk`.
public struct WalkProgress: Sendable {
    /// Files counted so far.
    public let files: Int
    /// Allocated bytes counted so far.
    public let allocatedBytes: Int64
    /// A folder being read right now.
    public let currentPath: URL?

    init(files: Int, allocatedBytes: Int64, currentPath: URL?) {
        self.files = files
        self.allocatedBytes = allocatedBytes
        self.currentPath = currentPath
    }
}

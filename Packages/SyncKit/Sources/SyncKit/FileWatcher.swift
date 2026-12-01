import CoreServices
import Darwin
import Foundation
import Synchronization

/// Reports which synced items changed on disk.
///
/// Folder items are watched recursively with FSEvents, which coalesces bursts
/// of changes for ``latency``. Single-file items are watched non-recursively
/// with `kqueue` vnode sources on each file and its immediate parent folder,
/// so watching `~/.zshrc` or a plist in `~/Library/Preferences` ignores changes
/// in subfolders and elsewhere in the directory tree.
final class FileWatcher: Sendable {
    /// How long FSEvents gathers folder changes before reporting them.
    static let latency: CFTimeInterval = 1.0
    /// How long single-file vnode events coalesce before reporting them.
    static let fileLatency: TimeInterval = 0.25

    /// What a folder stream's callback needs. The stream retains it, so a
    /// callback still in flight when the stream is torn down never touches
    /// freed memory.
    private final class Target: Sendable {
        let folders: [(id: String, path: String)]
        let onChange: @Sendable (Set<String>) -> Void

        init(folders: [(id: String, path: String)], onChange: @escaping @Sendable (Set<String>) -> Void) {
            self.folders = folders
            self.onChange = onChange
        }
    }

    /// An item's path as the file system reports it, and whether it's a single file.
    private struct Root: Equatable, Sendable {
        let path: String
        let isFile: Bool
    }

    /// Lightweight `lstat` metadata used to detect whether a single-file item
    /// actually changed when its parent directory receives a write event.
    private struct FileStat: Equatable, Sendable {
        let exists: Bool
        let device: dev_t
        let inode: UInt64
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int

        /// Reads `lstat` metadata for `path`, returning `exists: false` with
        /// zeroed fields when the path does not exist or cannot be stat'd.
        static func read(_ path: String) -> FileStat {
            var info = stat()
            guard lstat(path, &info) == 0 else {
                return FileStat(exists: false, device: 0, inode: 0, size: 0, mtimeSec: 0, mtimeNsec: 0)
            }
            return FileStat(
                exists: true,
                device: info.st_dev,
                inode: info.st_ino,
                size: info.st_size,
                mtimeSec: info.st_mtimespec.tv_sec,
                mtimeNsec: info.st_mtimespec.tv_nsec
            )
        }
    }

    /// Non-recursive vnode watcher for all single-file items in the current watch set.
    private final class SingleFileMonitor: Sendable {
        /// Vnode events indicating the watched path's inode was unlinked,
        /// renamed, or its volume was unmounted, so the source must re-arm.
        private static var replacedMask: DispatchSource.FileSystemEvent { [.delete, .rename, .revoke] }

        /// Watched state for one single-file item.
        private struct Entry {
            let path: String
            var stat: FileStat
            var source: DispatchSourceFileSystemObject?
        }

        /// Vnode source watching a parent folder, or its nearest existing
        /// ancestor while the parent itself does not exist.
        private struct ParentWatch {
            let watchedPath: String
            let source: DispatchSourceFileSystemObject
        }

        /// Mutable monitor state protected by `inner`.
        private struct Inner: @unchecked Sendable {
            var isStopped = false
            var entries: [String: Entry] = [:]
            var parentWatches: [String: ParentWatch] = [:]
            var byParent: [String: [String]] = [:]
            var pendingIDs: Set<String> = []
            var pendingFlush: DispatchWorkItem?
        }

        private let queue: DispatchQueue
        private let onChange: @Sendable (Set<String>) -> Void
        private let inner = Mutex(Inner())

        /// Starts watching each single file in `files`, delivering coalesced
        /// item ID batches on `queue` to `onChange`.
        init(files: [(id: String, path: String)], queue: DispatchQueue, onChange: @escaping @Sendable (Set<String>) -> Void) {
            self.queue = queue
            self.onChange = onChange
            var parents: Set<String> = []
            inner.withLock { state in
                for file in files {
                    let parent = (file.path as NSString).deletingLastPathComponent
                    state.entries[file.id] = Entry(
                        path: file.path,
                        stat: FileStat.read(file.path),
                        source: nil
                    )
                    state.byParent[parent, default: []].append(file.id)
                    parents.insert(parent)
                }
            }
            for file in files {
                armFileSource(id: file.id)
            }
            for parent in parents {
                armParentSource(parent: parent)
            }
        }

        /// Cancels all vnode sources and pending coalesced deliveries.
        func stop() {
            let (sources, workItem) = inner.withLock { state -> ([DispatchSourceFileSystemObject], DispatchWorkItem?) in
                state.isStopped = true
                var all: [DispatchSourceFileSystemObject] = []
                all.reserveCapacity(state.entries.count + state.parentWatches.count)
                for (id, entry) in state.entries {
                    if let source = entry.source {
                        all.append(source)
                        state.entries[id]?.source = nil
                    }
                }
                for watch in state.parentWatches.values {
                    all.append(watch.source)
                }
                state.parentWatches.removeAll()
                state.pendingIDs.removeAll()
                let work = state.pendingFlush
                state.pendingFlush = nil
                return (all, work)
            }
            workItem?.cancel()
            for source in sources {
                source.cancel()
            }
        }

        /// Opens `id`'s current inode with `O_EVTONLY` and activates a vnode
        /// source on it. Sources are always resumed before releasing `inner`
        /// so a concurrent ``stop()`` never cancels an inactive source.
        private func armFileSource(id: String) {
            let path = inner.withLock { state -> String? in
                guard !state.isStopped else { return nil }
                return state.entries[id]?.path
            }
            guard let path else { return }
            let fd = open(path, O_EVTONLY)
            guard fd >= 0 else { return }
            let replaced = inner.withLock { state -> DispatchSourceFileSystemObject? in
                guard !state.isStopped, state.entries[id] != nil else {
                    close(fd)
                    return nil
                }
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd,
                    eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke],
                    queue: queue
                )
                source.setCancelHandler { close(fd) }
                source.setEventHandler { [weak self, weak source] in
                    guard let self, let source else { return }
                    self.fileEvent(id: id, flags: source.data)
                }
                let previous = state.entries[id]?.source
                state.entries[id]?.source = source
                source.resume()
                return previous
            }
            replaced?.cancel()
        }

        /// Watches `parent` (or its nearest existing ancestor if `parent` is
        /// currently missing) so file creation, atomic rename-over, and parent
        /// recreation are detected without recursive directory watching.
        private func armParentSource(parent: String) {
            let active = inner.withLock { !$0.isStopped }
            guard active else { return }
            guard let (watchedPath, fd) = Self.openNearestDirectory(for: parent) else { return }
            let replaced = inner.withLock { state -> DispatchSourceFileSystemObject? in
                guard !state.isStopped else {
                    close(fd)
                    return nil
                }
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd,
                    eventMask: [.write, .delete, .rename, .revoke],
                    queue: queue
                )
                source.setCancelHandler { close(fd) }
                source.setEventHandler { [weak self, weak source] in
                    guard let self, let source else { return }
                    self.parentEvent(parent: parent, watchedPath: watchedPath, flags: source.data)
                }
                let previous = state.parentWatches[parent]?.source
                state.parentWatches[parent] = ParentWatch(watchedPath: watchedPath, source: source)
                source.resume()
                return previous
            }
            replaced?.cancel()
        }

        /// Handles a direct vnode event on `id`, re-arming if the file was
        /// replaced or deleted and enqueueing a coalesced report.
        private func fileEvent(id: String, flags: DispatchSource.FileSystemEvent) {
            let needsRearm = inner.withLock { state -> Bool? in
                guard !state.isStopped, var entry = state.entries[id] else { return nil }
                let current = FileStat.read(entry.path)
                let replaced = !flags.isDisjoint(with: Self.replacedMask) || current.inode != entry.stat.inode
                entry.stat = current
                if replaced {
                    entry.source?.cancel()
                    entry.source = nil
                }
                state.entries[id] = entry
                return replaced
            }
            guard let needsRearm else { return }
            if needsRearm {
                armFileSource(id: id)
            }
            enqueueReport([id])
        }

        /// Handles a parent or ancestor directory event: re-arms the directory
        /// watch if the watched directory moved or a closer parent appeared,
        /// then `lstat`s each watched file in `parent` and reports only those
        /// whose metadata changed.
        private func parentEvent(parent: String, watchedPath: String, flags: DispatchSource.FileSystemEvent) {
            let shouldRearmParent = !flags.isDisjoint(with: Self.replacedMask)
                || (watchedPath != parent && Self.nearestExistingDirectory(for: parent) != watchedPath)
            if shouldRearmParent {
                armParentSource(parent: parent)
            }
            let (changedIDs, rearmIDs) = inner.withLock { state -> (Set<String>, [String]) in
                guard !state.isStopped, let ids = state.byParent[parent] else { return ([], []) }
                var changed: Set<String> = []
                var rearm: [String] = []
                for id in ids {
                    guard var entry = state.entries[id] else { continue }
                    let current = FileStat.read(entry.path)
                    guard current != entry.stat else { continue }
                    let inodeChanged = current.inode != entry.stat.inode || current.exists != entry.stat.exists
                    entry.stat = current
                    if inodeChanged {
                        entry.source?.cancel()
                        entry.source = nil
                        if current.exists {
                            rearm.append(id)
                        }
                    }
                    state.entries[id] = entry
                    changed.insert(id)
                }
                return (changed, rearm)
            }
            for id in rearmIDs {
                armFileSource(id: id)
            }
            if !changedIDs.isEmpty {
                enqueueReport(changedIDs)
            }
        }

        /// Opens `path` or its nearest existing ancestor with `O_EVTONLY`.
        private static func openNearestDirectory(for path: String) -> (String, Int32)? {
            var current = path
            while !current.isEmpty {
                let fd = open(current, O_EVTONLY)
                if fd >= 0 {
                    return (current, fd)
                }
                let next = (current as NSString).deletingLastPathComponent
                if next == current { break }
                current = next
            }
            return nil
        }

        /// Returns `path` or the nearest ancestor that currently exists on disk.
        private static func nearestExistingDirectory(for path: String) -> String? {
            var current = path
            while !current.isEmpty {
                if access(current, F_OK) == 0 {
                    return current
                }
                let next = (current as NSString).deletingLastPathComponent
                if next == current { break }
                current = next
            }
            return nil
        }

        /// Coalesces `ids` for ``FileWatcher/fileLatency`` before invoking `onChange`.
        private func enqueueReport(_ ids: Set<String>) {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let batch = self.inner.withLock { state -> Set<String> in
                    state.pendingFlush = nil
                    guard !state.isStopped else { return [] }
                    let batch = state.pendingIDs
                    state.pendingIDs.removeAll()
                    return batch
                }
                if !batch.isEmpty {
                    self.onChange(batch)
                }
            }
            let scheduled = inner.withLock { state -> Bool in
                guard !state.isStopped else { return false }
                state.pendingIDs.formUnion(ids)
                state.pendingFlush?.cancel()
                state.pendingFlush = work
                return true
            }
            guard scheduled else { return }
            queue.asyncAfter(deadline: .now() + FileWatcher.fileLatency, execute: work)
        }
    }

    /// The running folder stream, single-file monitor, and watched roots.
    private struct State: @unchecked Sendable {
        var stream: FSEventStreamRef?
        var fileMonitor: SingleFileMonitor?
        var roots: [String: Root] = [:]
        var isWatching = false
    }

    private let onChange: @Sendable (Set<String>) -> Void
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "dev.bunch.SyncKit.watcher")

    /// Creates a watcher that calls `onChange` with the IDs of the items
    /// whose files changed.
    init(onChange: @escaping @Sendable (Set<String>) -> Void) {
        self.onChange = onChange
    }

    deinit {
        stopAll()
    }

    /// Watches `items` instead of whatever was watched before.
    func watch(_ items: [(id: String, url: URL, isFile: Bool)]) {
        let roots = Dictionary(items.map { ($0.id, Root(path: SyncLocations.realPath($0.url), isFile: $0.isFile)) }, uniquingKeysWith: { first, _ in first })
        let unchanged = state.withLock { $0.isWatching && $0.roots == roots }
        guard !unchanged else { return }
        stopAll()

        let folderRoots = roots.compactMap { id, root in root.isFile ? nil : (id: id, path: root.path) }
        let fileRoots = roots.compactMap { id, root in root.isFile ? (id: id, path: root.path) : nil }

        let stream = startFolderStream(folders: folderRoots)
        let fileMonitor = fileRoots.isEmpty ? nil : SingleFileMonitor(files: fileRoots, queue: queue, onChange: onChange)

        state.withLock { state in
            state.stream = stream
            state.fileMonitor = fileMonitor
            state.roots = roots
            state.isWatching = true
        }
    }

    /// Stops watching.
    func stop() {
        stopAll()
        state.withLock { state in
            state.roots = [:]
            state.isWatching = false
        }
    }

    /// Creates and starts an FSEvents stream for `folders`, or returns nil when
    /// there are no folder items to watch.
    private func startFolderStream(folders: [(id: String, path: String)]) -> FSEventStreamRef? {
        let watched = Set(folders.map(\.path))
        guard !watched.isEmpty else { return nil }

        let target = Unmanaged.passRetained(Target(folders: folders, onChange: onChange))
        var context = FSEventStreamContext(
            version: 0,
            info: target.toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<Target>.fromOpaque(info).retain()
                return UnsafeRawPointer(info)
            },
            release: { info in
                guard let info else { return }
                Unmanaged<Target>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let target = Unmanaged<Target>.fromOpaque(info).takeUnretainedValue()
            let changed = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            FileWatcher.reportFolders(changed.prefix(count), to: target)
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        let stream = FSEventStreamCreate(nil, callback, &context, Array(watched) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), Self.latency, flags)
        target.release()
        guard let stream else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        return stream
    }

    /// Tears down the active FSEvents stream and single-file monitor.
    private func stopAll() {
        let (stream, fileMonitor) = state.withLock { state -> (FSEventStreamRef?, SingleFileMonitor?) in
            defer {
                state.stream = nil
                state.fileMonitor = nil
            }
            return (state.stream, state.fileMonitor)
        }
        fileMonitor?.stop()
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    /// Maps changed `paths` to the watched folder items in `target` they belong to.
    private static func reportFolders(_ paths: some Sequence<String>, to target: Target) {
        var changed: Set<String> = []
        for path in paths {
            for folder in target.folders {
                if path == folder.path || (path.hasPrefix(folder.path) && path.utf8.dropFirst(folder.path.utf8.count).first == 0x2F) {
                    changed.insert(folder.id)
                }
            }
        }
        if !changed.isEmpty {
            target.onChange(changed)
        }
    }
}

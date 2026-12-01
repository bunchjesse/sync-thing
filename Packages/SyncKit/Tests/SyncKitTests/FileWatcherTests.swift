import Foundation
import Testing
@testable import SyncKit

struct FileWatcherTests {
    /// A change inside a watched folder is reported for its item, even when
    /// the folder's path runs through a symbolic link, as `/var` and `/tmp`
    /// do, so FSEvents reports a different path than the item's.
    @Test func reportsChangesInAFolderReachedThroughASymlink() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let folder = directory.url.appending(path: "Notes", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(SyncLocations.realPath(folder) != folder.path(percentEncoded: false))

        let (changes, continuation) = AsyncStream.makeStream(of: Set<String>.self)
        let watcher = FileWatcher { continuation.yield($0) }
        watcher.watch([(id: "~/Notes", url: folder, isFile: false)])
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        try Data("hi".utf8).write(to: folder.appending(path: "new.txt"))
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            continuation.finish()
        }
        defer { timeout.cancel() }

        #expect(await changes.first { _ in true } == ["~/Notes"])
    }

    /// A change to a single-file item is reported for it, and a change to a
    /// sibling of the file isn't.
    @Test func reportsChangesToASingleFile() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let file = directory.url.appending(path: ".zshrc")
        try Data("a".utf8).write(to: file)

        let (changes, continuation) = AsyncStream.makeStream(of: Set<String>.self)
        let watcher = FileWatcher { continuation.yield($0) }
        watcher.watch([(id: "~/.zshrc", url: file, isFile: true)])
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        try Data("sibling".utf8).write(to: directory.url.appending(path: "other.txt"))
        try await Task.sleep(for: .milliseconds(300))
        try Data("b".utf8).write(to: file)
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            continuation.finish()
        }
        defer { timeout.cancel() }

        for await changed in changes {
            #expect(changed == ["~/.zshrc"])
            break
        }
    }

    /// Watching a new set of items stops reporting the old ones.
    @Test func rewatchingReplacesTheOldItems() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let old = directory.url.appending(path: "Old", directoryHint: .isDirectory)
        let new = directory.url.appending(path: "New", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)

        let (changes, continuation) = AsyncStream.makeStream(of: Set<String>.self)
        let watcher = FileWatcher { continuation.yield($0) }
        watcher.watch([(id: "~/Old", url: old, isFile: false)])
        watcher.watch([(id: "~/New", url: new, isFile: false)])
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        try Data("x".utf8).write(to: old.appending(path: "a.txt"))
        try Data("x".utf8).write(to: new.appending(path: "a.txt"))
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            continuation.finish()
        }
        defer { timeout.cancel() }

        #expect(await changes.first { _ in true } == ["~/New"])
    }

    /// Replacing a single file atomically (writing a temp file and renaming
    /// over it) reports the change and re-arms the watcher on the new inode
    /// so later edits are reported too.
    @Test func singleFileAtomicReplaceIsReported() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let file = directory.url.appending(path: ".zshrc")
        try Data("v1".utf8).write(to: file)

        let (changes, continuation) = AsyncStream.makeStream(of: Set<String>.self)
        let watcher = FileWatcher { continuation.yield($0) }
        watcher.watch([(id: "~/.zshrc", url: file, isFile: true)])
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            continuation.finish()
        }
        defer { timeout.cancel() }

        let temp = directory.url.appending(path: ".zshrc.tmp")
        try Data("v2-atomic".utf8).write(to: temp)
        _ = try FileManager.default.replaceItemAt(file, withItemAt: temp)
        #expect(await changes.first { _ in true } == ["~/.zshrc"])

        try await Task.sleep(for: .milliseconds(350))
        try Data("v3-direct".utf8).write(to: file)
        #expect(await changes.first { _ in true } == ["~/.zshrc"])
    }

    /// Deleting a single file reports the deletion, and recreating the file
    /// later reports it again.
    @Test func singleFileDeleteAndRecreateIsReported() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let file = directory.url.appending(path: "config.toml")
        try Data("v1".utf8).write(to: file)

        let (changes, continuation) = AsyncStream.makeStream(of: Set<String>.self)
        let watcher = FileWatcher { continuation.yield($0) }
        watcher.watch([(id: "~/config.toml", url: file, isFile: true)])
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            continuation.finish()
        }
        defer { timeout.cancel() }

        try FileManager.default.removeItem(at: file)
        #expect(await changes.first { _ in true } == ["~/config.toml"])

        try await Task.sleep(for: .milliseconds(350))
        try Data("recreated".utf8).write(to: file)
        #expect(await changes.first { _ in true } == ["~/config.toml"])
    }

    /// Activity inside a subdirectory next to a single-file item doesn't
    /// trigger events for the single file.
    @Test func singleFileWatcherIgnoresSubdirectoryActivity() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let file = directory.url.appending(path: ".zshrc")
        let nested = directory.url.appending(path: "Sub/Deep", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("v1".utf8).write(to: file)

        let (changes, continuation) = AsyncStream.makeStream(of: Set<String>.self)
        let watcher = FileWatcher { continuation.yield($0) }
        watcher.watch([(id: "~/.zshrc", url: file, isFile: true)])
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        try Data("noise".utf8).write(to: nested.appending(path: "a.txt"))
        try Data("more".utf8).write(to: nested.appending(path: "b.txt"))

        let observed = await withTaskGroup(of: Set<String>?.self) { group in
            group.addTask { await changes.first { _ in true } }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(500))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        #expect(observed == nil)
    }

    /// Deleting and recreating a single-file item's parent folder re-arms the
    /// watcher so recreating and later editing the file are still reported.
    @Test func singleFileRecoversWhenParentFolderIsRecreated() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let parent = directory.url.appending(path: "AppConfig", directoryHint: .isDirectory)
        let file = parent.appending(path: "settings.toml")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try Data("v1".utf8).write(to: file)

        let (changes, continuation) = AsyncStream.makeStream(of: Set<String>.self)
        let watcher = FileWatcher { continuation.yield($0) }
        watcher.watch([(id: "~/AppConfig/settings.toml", url: file, isFile: true)])
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            continuation.finish()
        }
        defer { timeout.cancel() }

        try FileManager.default.removeItem(at: parent)
        #expect(await changes.first { _ in true } == ["~/AppConfig/settings.toml"])

        try await Task.sleep(for: .milliseconds(350))
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try Data("v2".utf8).write(to: file)
        #expect(await changes.first { _ in true } == ["~/AppConfig/settings.toml"])

        try await Task.sleep(for: .milliseconds(350))
        try Data("v3".utf8).write(to: file)
        #expect(await changes.first { _ in true } == ["~/AppConfig/settings.toml"])
    }
}

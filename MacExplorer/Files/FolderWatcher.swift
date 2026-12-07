import CoreServices
import Darwin
import Foundation
import os

/// Calls `onChange` (on the main thread) when the items of one folder change, when the date
/// of one of its subfolders changes, or when the folder itself is renamed, moved or deleted.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let path: String
    private let onChange: () -> Void
    /// The date each direct subfolder had at its last event.
    private var subfolderDates: [String: Stamp] = [:]

    private struct Stamp: Equatable {
        let seconds: Int
        let nanoseconds: Int
    }

    init(folder: URL, onChange: @escaping () -> Void) {
        path = FolderIdentity.fileSystemPath(folder)
        self.onChange = onChange
        start()
    }

    isolated deinit {
        stop()
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func start() {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot)
        guard
            let stream = FSEventStreamCreate(
                kCFAllocatorDefault, folderWatcherCallback, &context, [path] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.25, flags)
        else {
            Log.files.error("Cannot watch \(self.path, privacy: .private)")
            return
        }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    fileprivate func handle(paths: [String], rootChanged: Bool, mustRescan: Bool) {
        // Directory-level events name the folder whose items changed. A subfolder's own items
        // are not listed here, but its date is (Date Modified, and sorting by it).
        var relevant = rootChanged || mustRescan
        for event in paths {
            let trimmed = event.count > 1 && event.hasSuffix("/") ? String(event.dropLast()) : event
            if trimmed == path {
                relevant = true
            } else if (trimmed as NSString).deletingLastPathComponent == path, subfolderDateChanged(trimmed) {
                relevant = true
            }
        }
        if relevant { onChange() }
    }

    /// Writing to a file inside a subfolder reports the subfolder too but leaves its date
    /// alone, so only a new date counts. The date the list shows is not known here, so a
    /// subfolder's first event always counts.
    private func subfolderDateChanged(_ subfolder: String) -> Bool {
        var info = stat()
        guard lstat(subfolder, &info) == 0 else { return true }
        let stamp = Stamp(seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
        defer { subfolderDates[subfolder] = stamp }
        return subfolderDates[subfolder] != stamp
    }
}

private nonisolated func folderWatcherCallback(
    _ stream: ConstFSEventStreamRef,
    _ info: UnsafeMutableRawPointer?,
    _ count: Int,
    _ paths: UnsafeMutableRawPointer,
    _ flags: UnsafePointer<FSEventStreamEventFlags>,
    _ ids: UnsafePointer<FSEventStreamEventId>
) {
    guard let info else { return }
    let cPaths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
    var changed: [String] = []
    var rootChanged = false
    var mustRescan = false
    for index in 0..<count {
        changed.append(String(cString: cPaths[index]))
        if flags[index] & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged) != 0 { rootChanged = true }
        if flags[index] & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0 { mustRescan = true }
    }
    let address = UInt(bitPattern: info)
    // The stream is scheduled on the main queue.
    MainActor.assumeIsolated {
        guard let pointer = UnsafeRawPointer(bitPattern: address) else { return }
        let watcher = Unmanaged<FolderWatcher>.fromOpaque(pointer).takeUnretainedValue()
        watcher.handle(paths: changed, rootChanged: rootChanged, mustRescan: mustRescan)
    }
}

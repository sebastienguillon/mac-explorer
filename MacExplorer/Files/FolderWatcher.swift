import CoreServices
import Darwin
import Foundation
import os

/// Calls `onChange` on the main thread when a watched folder's items change, when a direct
/// subfolder's modification date changes, or when the folder itself is renamed/moved/deleted.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let path: String
    private let foldedPath: String
    private let onChange: () -> Void
    private var subfolderDates: [String: Stamp] = [:]
    private static let subfolderCacheLimit = 2048

    private struct Stamp: Equatable {
        let seconds: Int
        let nanoseconds: Int
    }

    init(folder: URL, onChange: @escaping () -> Void) {
        path = FolderPath.normalised(FolderIdentity.fileSystemPath(folder))
        foldedPath = path.lowercased()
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
        if rootChanged || mustRescan {
            onChange()
            return
        }
        for event in paths {
            let trimmed = FolderPath.normalised(event)
            let folded = trimmed.lowercased()
            // Match case-insensitively so FAT/exFAT/APFS casing differences never drop events,
            // and short-circuit immediately on the first relevant change.
            if folded == foldedPath {
                onChange()
                return
            }
            if FolderPath.parent(of: folded) == foldedPath, subfolderDateChanged(trimmed) {
                onChange()
                return
            }
        }
    }

    private func subfolderDateChanged(_ subfolder: String) -> Bool {
        var info = stat()
        guard lstat(subfolder, &info) == 0 else {
            subfolderDates.removeValue(forKey: subfolder)
            return true
        }
        let stamp = Stamp(seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
        if subfolderDates.count >= Self.subfolderCacheLimit, subfolderDates[subfolder] == nil {
            subfolderDates.removeAll(keepingCapacity: true)
        }
        let previous = subfolderDates[subfolder]
        subfolderDates[subfolder] = stamp
        return previous != stamp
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
    changed.reserveCapacity(count)
    var rootChanged = false
    var mustRescan = false
    for index in 0..<count {
        changed.append(String(cString: cPaths[index]))
        if flags[index] & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged) != 0 { rootChanged = true }
        if flags[index] & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0 { mustRescan = true }
    }
    let address = UInt(bitPattern: info)
    MainActor.assumeIsolated {
        guard let pointer = UnsafeRawPointer(bitPattern: address) else { return }
        let watcher = Unmanaged<FolderWatcher>.fromOpaque(pointer).takeUnretainedValue()
        watcher.handle(paths: changed, rootChanged: rootChanged, mustRescan: mustRescan)
    }
}

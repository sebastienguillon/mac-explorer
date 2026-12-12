import CoreServices
import Foundation
import Testing

@testable import MacExplorer

/// How the feed reads FSEvents (rule B18): paths relative to the volume's root on a mount that
/// keeps a history, absolute on one that does not; the CFString's own UTF-8, never decomposed;
/// the inode and flags of each event; and the replay cut at the current mount's own entry.
@Suite("The feed reads FSEvents")
struct FeedParsingTests {
    private let dirRenamed = FolderEventParser.isDirFlag | FolderEventParser.renamedFlag

    private func raw(_ path: String, _ flags: UInt32, id: UInt64 = 1, fileID: UInt64 = 42) -> RawFolderEvent {
        RawFolderEvent(id: id, path: path, flags: flags, fileID: fileID)
    }

    @Test func relativePathsAndAbsolutePathsAreBothRead() throws {
        let parser = FolderEventParser(mount: "/Volumes/MXST")
        #expect(parser.parse(raw("r/Photos", dirRenamed), arrival: 1) == .kept(FolderEvent(id: 1, path: "r/Photos", fileID: 42, flags: dirRenamed, arrival: 1)))
        #expect(parser.parse(raw("/Volumes/MXST/r/Photos", dirRenamed), arrival: 1) == .kept(FolderEvent(id: 1, path: "r/Photos", fileID: 42, flags: dirRenamed, arrival: 1)))
        // The root itself names no folder of the volume.
        #expect(parser.parse(raw("/Volumes/MXST", dirRenamed), arrival: 1) == .ignored)
        #expect(parser.parse(raw("", dirRenamed), arrival: 1) == .ignored)
        // A mount point spelled through a link: `realpath`'s spelling is taken off too.
        let scratch = try Scratch()
        let linked = FolderIdentity.fileSystemPath(scratch.root)
        let real = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        try #require(linked != real, "the temporary folder is not reached through a link")
        let through = FolderEventParser(mount: linked)
        #expect(through.relative(real + "/r/Photos") == "r/Photos")
        #expect(through.relative(linked + "/r/Photos") == "r/Photos")
    }

    @Test func pathOutsideTheMountIsDropped() {
        let parser = FolderEventParser(mount: "/Volumes/MXST")
        #expect(parser.parse(raw("/Volumes/Other/r", dirRenamed), arrival: 1) == .outside)
        #expect(parser.parse(raw("/Volumes/MXSTX/r", dirRenamed), arrival: 1) == .outside)
        var buffer = FeedBuffer()
        #expect(buffer.add(.outside, now: 1) == .outside)
        #expect(buffer.entries.isEmpty)
    }

    /// FSEvents gives the CFString; its UTF-8 is the name as typed (here composed), where
    /// `CFStringGetFileSystemRepresentation` would decompose it.
    @Test func nfcBytesAreKept() throws {
        let composed = "r/Caf\u{E9}"
        let entries = [
            [kFSEventStreamEventExtendedDataPathKey as String: composed, kFSEventStreamEventExtendedFileIDKey as String: NSNumber(value: 42)]
        ] as CFArray
        var flags: [UInt32] = [dirRenamed]
        var ids: [UInt64] = [7]
        let events = FSEventsFolderEventSource.events(
            count: 1, paths: unsafeBitCast(entries, to: UnsafeMutableRawPointer.self), flags: &flags, ids: &ids)
        let event = try #require(events.first)
        #expect(Array(event.path.utf8) == Array("r/Caf".utf8) + [0xC3, 0xA9])
        guard case .kept(let kept) = FolderEventParser(mount: "/Volumes/MXST").parse(event, arrival: 1) else {
            Issue.record("not kept")
            return
        }
        #expect(Array(kept.path.utf8) == Array(composed.utf8))
    }

    @Test func fileIDAndFlagsAreRead() throws {
        let entries = [
            [kFSEventStreamEventExtendedDataPathKey as String: "r/A", kFSEventStreamEventExtendedFileIDKey as String: NSNumber(value: 4_000_000_000 as UInt64)],
            [kFSEventStreamEventExtendedDataPathKey as String: "r/B"],
        ] as CFArray
        var flags: [UInt32] = [dirRenamed, FolderEventParser.historyDone]
        var ids: [UInt64] = [7, 8]
        let events = FSEventsFolderEventSource.events(
            count: 2, paths: unsafeBitCast(entries, to: UnsafeMutableRawPointer.self), flags: &flags, ids: &ids)
        #expect(events == [
            RawFolderEvent(id: 7, path: "r/A", flags: dirRenamed, fileID: 4_000_000_000),
            RawFolderEvent(id: 8, path: "r/B", flags: FolderEventParser.historyDone, fileID: 0),
        ])
        let parser = FolderEventParser(mount: "/Volumes/MXST")
        let isDir = FolderEventParser.isDirFlag
        let file = UInt32(kFSEventStreamEventFlagItemIsFile) | FolderEventParser.renamedFlag
        let created = isDir | UInt32(kFSEventStreamEventFlagItemCreated)
        let removed = isDir | FolderEventParser.removedFlag
        #expect(parser.parse(raw("r/A", file), arrival: 1) == .ignored)
        // A folder made: kept apart, for `arrivedByRename` only (finish pass); with Removed too
        // when FSEvents folded in the removal of the folder that stood there (FAT, made again at once).
        #expect(parser.parse(raw("r/A", created), arrival: 1) == .made(FolderEvent(id: 1, path: "r/A", fileID: 42, flags: created, arrival: 1)))
        #expect(parser.parse(raw("r/A", created | removed, id: 4), arrival: 1) == .made(FolderEvent(id: 4, path: "r/A", fileID: 42, flags: created | removed, arrival: 1)))
        // Made and renamed in one event (wm-new on FAT): a rename, as before.
        #expect(parser.parse(raw("r/A", created | FolderEventParser.renamedFlag), arrival: 1) == .kept(FolderEvent(id: 1, path: "r/A", fileID: 42, flags: created | FolderEventParser.renamedFlag, arrival: 1)))
        // A file made, and a folder made outside the mount or with no inode, give nothing.
        #expect(parser.parse(raw("r/f", UInt32(kFSEventStreamEventFlagItemIsFile) | UInt32(kFSEventStreamEventFlagItemCreated)), arrival: 1) == .ignored)
        #expect(parser.parse(raw("/Volumes/Other/r", created), arrival: 1) == .ignored)
        #expect(parser.parse(raw("r/A", created, fileID: 0), arrival: 1) == .ignored)
        #expect(parser.parse(raw("r/A", removed, id: 3), arrival: 2) == .removed(fileID: 42, id: 3, arrival: 2))
        // m1's FAT pattern: a rename's halves can carry Created or Removed too.
        #expect(parser.parse(raw("r/A2", removed | FolderEventParser.renamedFlag), arrival: 1) == .kept(FolderEvent(id: 1, path: "r/A2", fileID: 42, flags: removed | FolderEventParser.renamedFlag, arrival: 1)))
        // An inode that identifies nothing.
        #expect(parser.parse(raw("r/A", dirRenamed, fileID: 0), arrival: 1) == .ignored)
        #expect(parser.parse(raw("r/A", dirRenamed, fileID: UInt64(UInt32.max) + 1), arrival: 1) == .ignored)
        #expect(parser.parse(raw("", FolderEventParser.historyDone, id: 9), arrival: 1) == .historyDone(id: 9))
        for drop in [FolderEventParser.mustScanSubDirs, FolderEventParser.userDropped, FolderEventParser.kernelDropped, FolderEventParser.idsWrapped] {
            #expect(parser.parse(raw("r", drop), arrival: 1) == .dropped)
        }
        #expect(parser.parse(raw("", FolderEventParser.rootChanged, id: 0), arrival: 1) == .ignored)
        #expect(parser.parse(raw("", FolderEventParser.rootChanged, id: 5), arrival: 1) == .gone(id: 5))
        #expect(parser.parse(raw("", FolderEventParser.unmountFlag, id: 6), arrival: 1) == .gone(id: 6))
        #expect(parser.parse(raw("", FolderEventParser.mountFlag, id: 4), arrival: 1) == .mount(id: 4))
    }

    /// The replay keeps only what follows the current mount's own Mount entry, whatever order
    /// it comes in (history entries are sorted by path); live entries arm the timer.
    @Test func replayedEntriesBelowTheMountEntryAreIgnored() {
        let parser = FolderEventParser(mount: "/Volumes/MXST")
        var buffer = FeedBuffer()
        let removed = FolderEventParser.isDirFlag | FolderEventParser.removedFlag
        #expect(buffer.add(parser.parse(raw("r/new", dirRenamed, id: 12), arrival: 1), now: 1) == .none)
        #expect(buffer.add(parser.parse(raw("r/old", dirRenamed, id: 5), arrival: 1), now: 1) == .none)
        #expect(buffer.add(parser.parse(raw("r/gone", removed, id: 3, fileID: 9), arrival: 1), now: 1) == .none)
        #expect(buffer.add(parser.parse(raw("", FolderEventParser.mountFlag, id: 10), arrival: 1), now: 1) == .none)
        #expect(buffer.replaying)
        #expect(buffer.add(parser.parse(raw("", FolderEventParser.historyDone, id: 13), arrival: 1), now: 1) == .historyDone)
        #expect(buffer.entries.map(\.id) == [12])
        #expect(!buffer.wasRemoved(9))
        #expect(buffer.replayed == 1)
        #expect(buffer.add(parser.parse(raw("r/live", dirRenamed, id: 14), arrival: 2), now: 2) == .kept)
        // A minute later, both are gone from the buffer.
        buffer.prune(now: 2 + FeedBuffer.window + 1)
        #expect(buffer.entries.isEmpty)
        // A drop clears it, and the caps count as one.
        #expect(buffer.add(parser.parse(raw("r/x", dirRenamed, id: 15), arrival: 70), now: 70) == .kept)
        #expect(buffer.add(.dropped, now: 70) == .dropped)
        #expect(buffer.entries.isEmpty)
        var full = FeedBuffer()
        _ = full.add(.historyDone(id: 1), now: 0)
        var last = FeedBuffer.Effect.none
        for id in 0...FeedBuffer.entryCap {
            last = full.add(.kept(FolderEvent(id: UInt64(id), path: "r/\(id)", fileID: 42, flags: dirRenamed, arrival: 0)), now: 0)
        }
        #expect(last == .dropped)
        #expect(full.entries.isEmpty)
    }

    /// The folders made are kept apart from the renames (they plan nothing) for a minute, at
    /// most `madeCap` of them, the oldest dropped first and never the renames. A folder heard
    /// made counts only when nothing came for its inode since: no rename, and no removal but the
    /// one folded into its own event.
    @Test func foldersMadeAreKeptApartAndTheLatestEventDecides() {
        let parser = FolderEventParser(mount: "/Volumes/MXST")
        let created = FolderEventParser.isDirFlag | FolderEventParser.createdFlag
        let removed = FolderEventParser.isDirFlag | FolderEventParser.removedFlag
        var buffer = FeedBuffer()
        _ = buffer.add(.historyDone(id: 1), now: 0)
        // Made, removed and made again in one event: made, and the removal counts as one.
        #expect(buffer.add(parser.parse(raw("r/P/a", created | removed, id: 10, fileID: 7), arrival: 1), now: 1) == .none)
        #expect(buffer.entries.isEmpty)
        #expect(buffer.wasRemoved(7))
        #expect(buffer.latestMaking(of: 7)?.path == "r/P/a")
        #expect(buffer.latestRename(of: 7) == nil)
        // Renamed since: no longer made there.
        #expect(buffer.add(parser.parse(raw("r/P/a", dirRenamed, id: 11, fileID: 7), arrival: 2), now: 2) == .kept)
        #expect(buffer.latestMaking(of: 7) == nil)
        // Made, then removed: not this folder's making any more.
        #expect(buffer.add(parser.parse(raw("r/Q/n", created, id: 12, fileID: 8), arrival: 2), now: 2) == .none)
        #expect(buffer.latestMaking(of: 8)?.path == "r/Q/n")
        #expect(buffer.add(parser.parse(raw("r/Q/n", removed, id: 13, fileID: 8), arrival: 2), now: 2) == .none)
        #expect(buffer.latestMaking(of: 8) == nil)
        // Made again with the freed inode (FAT): that making counts.
        #expect(buffer.add(parser.parse(raw("r/Q/m", created, id: 14, fileID: 8), arrival: 3), now: 3) == .none)
        #expect(buffer.latestMaking(of: 8)?.path == "r/Q/m")
        // A minute later they are gone; a drop clears them.
        buffer.prune(now: 3 + FeedBuffer.window + 1)
        #expect(buffer.latestMaking(of: 8) == nil)
        #expect(buffer.add(parser.parse(raw("r/Q/k", created, id: 15, fileID: 9), arrival: 70), now: 70) == .none)
        #expect(buffer.add(.dropped, now: 70) == .dropped)
        #expect(buffer.latestMaking(of: 9) == nil)
        // A big tree made: the cap keeps the latest makings, and the renames are untouched.
        var big = FeedBuffer()
        _ = big.add(.historyDone(id: 1), now: 0)
        #expect(big.add(.kept(FolderEvent(id: 2, path: "r/kept", fileID: 3, flags: dirRenamed, arrival: 0)), now: 0) == .kept)
        var planned = 0
        for id in 0..<(3 * FeedBuffer.madeCap) {
            let event = FolderEvent(id: UInt64(10 + id), path: "r/\(id)", fileID: UInt64(100 + id), flags: created, arrival: 0)
            if big.add(.made(event), now: 0) != .none { planned += 1 }
        }
        #expect(planned == 0)
        #expect(big.made.count <= 2 * FeedBuffer.madeCap)
        #expect(big.latestMaking(of: UInt64(100 + 3 * FeedBuffer.madeCap - 1)) != nil)
        #expect(big.latestMaking(of: 100) == nil)
        #expect(big.entries.map(\.id) == [2])
    }

    /// A replay can take longer than the buffer's window (a mount session of 140,000 file events
    /// took 92 s on FAT32, and the renames made before them were lost). What it gave first is
    /// planned at HistoryDone all the same, and counts from then.
    @Test func replayLongerThanTheWindowKeepsWhatItGaveFirst() {
        let parser = FolderEventParser(mount: "/Volumes/MXST")
        var buffer = FeedBuffer()
        let removed = FolderEventParser.isDirFlag | FolderEventParser.removedFlag
        #expect(buffer.add(parser.parse(raw("r/B", dirRenamed, id: 5), arrival: 0), now: 0) == .none)
        #expect(buffer.add(parser.parse(raw("r/gone", removed, id: 6, fileID: 9), arrival: 0), now: 0) == .none)
        // The feed prunes at each delivery, and the replay goes on past the window.
        let done = FeedBuffer.window + 30
        buffer.prune(now: done)
        #expect(buffer.add(parser.parse(raw("", FolderEventParser.historyDone, id: 7), arrival: done), now: done) == .historyDone)
        buffer.prune(now: done)
        #expect(buffer.entries.map(\.id) == [5])
        #expect(buffer.wasRemoved(9))
        #expect(buffer.replayed == 1)
        // A minute from HistoryDone, as live entries.
        buffer.prune(now: done + FeedBuffer.window - 1)
        #expect(buffer.entries.map(\.id) == [5])
        buffer.prune(now: done + FeedBuffer.window + 1)
        #expect(buffer.entries.isEmpty)
        #expect(!buffer.wasRemoved(9))
    }
}

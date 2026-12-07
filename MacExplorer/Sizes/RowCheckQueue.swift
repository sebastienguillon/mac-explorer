import Darwin
import Foundation

/// Checks, off the main actor, whether cached rows still name the folder they were computed
/// for: a folder replaced under the same name, or gone, leaves its old row behind (§4.6 rule 4).
///
/// A serial utility queue: a slow volume never stalls the main thread, and the checks of one
/// delivery stay in order. `fstatat` with `AT_SYMLINK_NOFOLLOW_ANY`: the paths come from the
/// cache and a link anywhere in one must not send the check elsewhere (D24).
///
/// A folder moved away and back keeps its name and its inode: the event naming the folder
/// itself tells of that (`ChangeFlags.folderMoved`, rule 4a), not this check. (Step-2 review
/// round 2) Its change time did, here, only while nothing was added or removed in it afterwards.
nonisolated final class RowCheckQueue: Sendable {
    private let queue = DispatchQueue(label: "mx.sizes.rowcheck", qos: .utility)
    #if DEBUG
        /// Tests: called on the checking thread for each path.
        let willCheck: (@Sendable (String) -> Void)?

        init(willCheck: (@Sendable (String) -> Void)? = nil) {
            self.willCheck = willCheck
        }
    #else
        init() {}
    #endif

    /// Calls `completion` on the main actor with the paths that no longer exist, are no longer
    /// a folder reached without links, or are another folder now (a different inode).
    func check(_ rows: [(path: String, fileID: UInt64?)], completion: @escaping @MainActor @Sendable ([String]) -> Void) {
        let rows = rows.map { RowToCheck(path: $0.path, fileID: $0.fileID) }
        #if DEBUG
            let willCheck = willCheck
        #endif
        queue.async {
            var replaced: [String] = []
            for row in rows {
                #if DEBUG
                    willCheck?(row.path)
                #endif
                var info = stat()
                if fstatat(AT_FDCWD, row.path, &info, AT_SYMLINK_NOFOLLOW_ANY) != 0 {
                    // Gone, or a link or a file now stands somewhere on its path. Other errors
                    // (no permission to look) prove nothing.
                    if errno == ENOENT || errno == ENOTDIR || errno == ELOOP { replaced.append(row.path) }
                } else if (info.st_mode & S_IFMT) != S_IFDIR {
                    replaced.append(row.path)
                } else if let fileID = row.fileID, UInt64(info.st_ino) != fileID {
                    replaced.append(row.path)
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(replaced) }
            }
        }
    }

    private struct RowToCheck: Sendable {
        let path: String
        let fileID: UInt64?
    }
}

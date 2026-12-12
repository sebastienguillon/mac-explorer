import AppKit
import Darwin
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

// MARK: Real volumes

/// The copies of one disk image a test attaches, each `-nobrowse` at a mount point of its own
/// under `MX_VOLUME_DIR`: FAT and exFAT volumes for real, where the test machine's own volumes
/// keep inodes. All of them are detached, and their folder removed, when the test ends.
@MainActor
final class RealVolumes {
    private let image: URL
    private let base: URL
    private var volumes: [RealVolume] = []

    fileprivate init(image: URL, base: URL) throws {
        self.image = image
        self.base = base
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    /// A file of the test's own, beside the images (a settings file).
    func file(_ name: String) -> URL { base.appendingPathComponent(name) }

    /// A copy named `name` of the image, or of `other`'s as it is now (`other` detached: what
    /// was made on it is in the copy), to attach at the mount point `mount`. Two copies given
    /// one mount point are attached in turn.
    func volume(_ name: String = "image", copying other: RealVolume? = nil, mountedAt mount: String = "vol") throws -> RealVolume {
        let copy = base.appendingPathComponent(name + ".dmg")
        try FileManager.default.copyItem(at: other?.image ?? image, to: copy)
        let mountPoint = base.appendingPathComponent(mount)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let volume = RealVolume(image: copy, mountPoint: mountPoint)
        volumes.append(volume)
        return volume
    }

    fileprivate func cleanUp() {
        for volume in volumes { volume.detach(forced: true) }
        try? FileManager.default.removeItem(at: base)
    }
}

/// One copy of a disk image, attached or not.
@MainActor
final class RealVolume {
    fileprivate let image: URL
    private let mountPoint: URL
    /// The mount point as `realpath` spells it, once attached.
    private(set) var path = ""
    private var isAttached = false

    fileprivate init(image: URL, mountPoint: URL) {
        self.image = image
        self.mountPoint = mountPoint
    }

    /// Attaches the image: a new mount session, in which no folder was looked up yet. The names
    /// remembered for keys are forgotten, as the app does when it is told of the mount
    /// (`AppDelegate.volumesDidChange`): that notice comes later, on the main run loop, and a
    /// test goes on at once. `forgetting` false leaves it to the notice.
    func attach(forgetting: Bool = true) throws {
        try #require(!isAttached)
        try #require(hdiutil(["attach", "-nobrowse", "-noautoopen", "-mountpoint", mountPoint.path, image.path]) == 0)
        isAttached = true
        if forgetting { FolderSpelling.forgetAll() }
        path = try #require(FolderIdentity.canonicalPath(of: mountPoint))
    }

    /// Detaches it, as a stick taken out: what was written is in the image.
    func detach(forced: Bool = false) {
        guard isAttached else { return }
        if forced || hdiutil(["detach", mountPoint.path]) != 0 { _ = hdiutil(["detach", mountPoint.path, "-force"]) }
        isAttached = false
    }

    /// Detaches it as the user's Eject does (never forced): `hdiutil`'s exit status. An eject
    /// that fails ("Resource busy") leaves it attached, for `cleanUp` to force.
    func detachReporting() -> Int32 {
        guard isAttached else { return 0 }
        let status = hdiutil(["detach", mountPoint.path])
        if status == 0 { isAttached = false }
        return status
    }

    /// The stick taken out and put back, after a quiet moment. The moment is for the test's
    /// other process to be the first to look in the new mount session: whatever watches the
    /// test's folder (a file watcher, an indexer) looks at what was made on the volume a moment
    /// after it was made, in the kernel's spelling of then. Detached at once, the volume was
    /// back before it looked: it was then the first to look, and the kernel spelled the folders
    /// as in the session before, in up to 22 of 24 runs; after 3 s, in none of 16 [WP7,
    /// `mxspike-MXSpikeWP7LookTests`].
    func reattach() async throws {
        try await Task.sleep(for: .seconds(3))
        detach()
        try attach()
    }

    func url(_ relative: String) -> URL {
        URL(fileURLWithPath: relative.isEmpty ? path : path + "/" + relative, isDirectory: true)
    }

    /// The folder at `relative` as the app finds it. A `URL` spells names decomposed whatever
    /// it is given: a spelling to be looked up byte for byte goes through `Darwin` (`makeFolders`,
    /// `inode`) or another process (`lookedUpByAnotherProcess`).
    func identity(_ relative: String) throws -> FolderIdentity {
        try #require(FolderIdentity.resolve(url(relative)), "\(relative)")
    }

    /// What the row at the key `relative` holds, whichever folder it was made for: read through
    /// an identity built without looking, which is given a row by path alone.
    func row(_ store: FolderSettingsStore, _ relative: String) throws -> FolderViewOverrides {
        let root = try identity("")
        return store.overrides(
            for: FolderIdentity(
                key: FolderKey(volume: root.key.volume, path: relative), url: url(relative), inode: 0,
                volumeRootPath: root.volumeRootPath, supportsPersistentIDs: false))
    }

    /// Folders made in this order, each spelled exactly as given ("P\u{E9}" stays composed).
    func makeFolders(_ relatives: String...) {
        for relative in relatives { #expect(Darwin.mkdir(path + "/" + relative, 0o755) == 0, "mkdir \(relative): errno \(errno)") }
    }

    func rename(_ old: String, _ new: String) {
        #expect(Darwin.rename(path + "/" + old, path + "/" + new) == 0, "rename \(old) \(new): errno \(errno)")
    }

    /// The folder at `relative` and all it holds, removed.
    func remove(_ relative: String) throws {
        try FileManager.default.removeItem(atPath: path + "/" + relative)
    }

    /// The inode of the folder reached by `relative`, spelled exactly as given.
    func inode(_ relative: String) throws -> UInt64 {
        var info = stat()
        try #require(lstat(path + "/" + relative, &info) == 0, "lstat \(relative): errno \(errno)")
        try #require(info.st_mode & S_IFMT == S_IFDIR, "\(relative) is not a folder")
        return UInt64(info.st_ino)
    }

    var device: Int32 {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_dev : -1
    }

    /// The names the listing of `relative` gives its folders, byte for byte.
    func listedFolders(in relative: String) -> [[UInt8]] {
        guard let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name), let stream = opendir(path + "/" + relative) else {
            return []
        }
        defer { closedir(stream) }
        var names: [[UInt8]] = []
        while let record = readdir(stream) {
            guard record.pointee.d_type == UInt8(DT_DIR) else { continue }
            let name = UnsafeRawBufferPointer(start: UnsafeRawPointer(record) + nameOffset, count: Int(record.pointee.d_namlen))
            if name.first != UInt8(ascii: ".") { names.append(Array(name)) }
        }
        return names
    }

    /// The volume's UUID as the kernel gives it (what the app read as the volume key before a
    /// FAT volume mounted second took DiskArbitration's).
    var kernelUUID: String? {
        (try? URL(fileURLWithPath: path, isDirectory: true).resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
    }
}

/// Runs `body` with the copies it makes of the image the environment variable `variable` names
/// (`MX_FAT_IMAGE`, `MX_FAT16_IMAGE`, `MX_EXFAT_IMAGE`; nothing is run without it). Opt-in:
/// `MX_VOLUME_TESTS=1`, and `MX_VOLUME_DIR` a folder of the session's own for the copies and
/// their mount points.
@MainActor
func withRealVolumes(_ variable: String, _ body: (RealVolumes) async throws -> Void) async throws {
    let environment = ProcessInfo.processInfo.environment
    let directory = try #require(environment["MX_VOLUME_DIR"])
    guard let image = environment[variable] else { return }
    let volumes = try RealVolumes(
        image: URL(fileURLWithPath: image),
        base: URL(fileURLWithPath: directory).appendingPathComponent("real-\(UUID().uuidString)"))
    defer { volumes.cleanUp() }
    try await body(volumes)
}

/// Another process looks `path` up, spelled exactly as given (`/bin/ls -d`): on FAT and exFAT
/// the first lookup of a mount session decides how the kernel spells a folder from then on, and
/// it is often another process's. True when it found the item.
nonisolated func lookedUpByAnotherProcess(_ path: String) -> Bool {
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    // `strdup` keeps the bytes: `Process` and `URL` would spell the name decomposed.
    var arguments: [UnsafeMutablePointer<CChar>?] = ["/bin/ls", "-d", path].map { strdup($0) } + [nil]
    defer { for argument in arguments { free(argument) } }
    var child = pid_t()
    guard posix_spawn(&child, "/bin/ls", &actions, nil, &arguments, nil) == 0 else { return false }
    var status: Int32 = 0
    while waitpid(child, &status, 0) == -1, errno == EINTR {}
    return status == 0
}

/// Another process (`/usr/bin/touch`) makes an empty file at `path`. True when it did.
nonisolated func touchedByAnotherProcess(_ path: String) -> Bool {
    var arguments: [UnsafeMutablePointer<CChar>?] = ["/usr/bin/touch", path].map { strdup($0) } + [nil]
    defer { for argument in arguments { free(argument) } }
    var child = pid_t()
    guard posix_spawn(&child, "/usr/bin/touch", nil, nil, &arguments, nil) == 0 else { return false }
    var status: Int32 = 0
    while waitpid(child, &status, 0) == -1, errno == EINTR {}
    return status == 0
}

/// Another process (`/bin/rm -rf`) removes `path` and all it holds, spelled exactly as given. True
/// when it says it did (on exFAT a name it could not open is left in place [re3-sticks F7]).
nonisolated func removedByAnotherProcess(_ path: String) -> Bool {
    var arguments: [UnsafeMutablePointer<CChar>?] = ["/bin/rm", "-rf", path].map { strdup($0) } + [nil]
    defer { for argument in arguments { free(argument) } }
    var child = pid_t()
    guard posix_spawn(&child, "/bin/rm", nil, nil, &arguments, nil) == 0 else { return false }
    var status: Int32 = 0
    while waitpid(child, &status, 0) == -1, errno == EINTR {}
    return status == 0
}

/// The path and mark (`made_for`) of every row of the settings file at `database`, by path, read
/// on a connection of its own. Paths byte for byte: Strings call a composed and a decomposed
/// name equal.
private func storedMarks(in database: URL) throws -> [StoredMark] {
    var handle: OpaquePointer?
    try #require(sqlite3_open_v2(FolderIdentity.fileSystemPath(database), &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    defer { sqlite3_close(handle) }
    sqlite3_busy_timeout(handle, 2000)
    var statement: OpaquePointer?
    try #require(sqlite3_prepare_v2(handle, "SELECT path, made_for FROM folder_views ORDER BY path", -1, &statement, nil) == SQLITE_OK)
    defer { sqlite3_finalize(statement) }
    var rows: [StoredMark] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        let length = Int(sqlite3_column_bytes(statement, 0))
        let path = sqlite3_column_blob(statement, 0).map { Array(UnsafeRawBufferPointer(start: $0, count: length)) } ?? []
        // By bits: the mark "owner unknown" is -1.
        rows.append(
            StoredMark(path, sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : UInt64(bitPattern: sqlite3_column_int64(statement, 1))))
    }
    return rows
}

/// Every row of the settings file at `database`, column by column as text (the path as its
/// bytes in hexadecimal), read on a connection of its own: to tell that nothing was written.
private func storedRows(in database: URL) throws -> [[String]] {
    var handle: OpaquePointer?
    try #require(sqlite3_open_v2(FolderIdentity.fileSystemPath(database), &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    defer { sqlite3_close(handle) }
    sqlite3_busy_timeout(handle, 2000)
    var statement: OpaquePointer?
    try #require(sqlite3_prepare_v2(handle, "SELECT hex(path), * FROM folder_views ORDER BY id", -1, &statement, nil) == SQLITE_OK)
    defer { sqlite3_finalize(statement) }
    var rows: [[String]] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        rows.append(
            (0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "NULL"
            })
    }
    return rows
}

private nonisolated struct StoredMark: Equatable, CustomStringConvertible {
    var path: [UInt8]
    var madeFor: UInt64?

    init(_ path: [UInt8], _ madeFor: UInt64?) {
        self.path = path
        self.madeFor = madeFor
    }

    init(_ path: String, _ madeFor: UInt64?) { self.init(Array(path.utf8), madeFor) }

    /// Bytes outside printable ASCII as \xNN: the spelling is what is compared.
    var description: String {
        let spelled = path.map { $0 >= 0x20 && $0 < 0x7F ? String(UnicodeScalar($0)) : String(format: "\\x%02x", $0) }.joined()
        return "\(spelled) made_for=\(madeFor.map(String.init) ?? "-")"
    }
}

// MARK: Tests

/// Opt-in (`MX_VOLUME_TESTS=1`, `MX_VOLUME_DIR`, and `MX_FAT_IMAGE`, `MX_FAT16_IMAGE`,
/// `MX_EXFAT_IMAGE` for FAT32, FAT16 and exFAT): on `-nobrowse` copies of fresh images, what the
/// rest of the suite can only model on a volume that keeps inodes.
///
/// On FAT and exFAT the kernel spells a folder as the first lookup of the mount session did, in
/// any case and normalisation, so a key made of that changed from one session to the next and
/// choices were lost; a row keyed by path was given to whatever folder stood there; and the
/// second of two FAT volumes with one serial got a key that never came back. Here: the key is
/// spelled as the listings spell it, a row is kept for the folder it was made for, and that
/// second volume takes the key made from its serial [measured: known/names, known/stamps,
/// known/volumes]. Windows are offscreen (never ordered in). Nothing here uses a Trash.
@Suite("FAT and exFAT volumes, for real", .serialized, .enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"))
@MainActor
struct RealVolumeTests {
    nonisolated static let all = ["MX_FAT_IMAGE", "MX_FAT16_IMAGE", "MX_EXFAT_IMAGE"]
    nonisolated static let fat = ["MX_FAT_IMAGE", "MX_FAT16_IMAGE"]

    // MARK: Helpers

    private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    /// The same bytes: String equality calls a composed and a decomposed name equal.
    private func sameBytes(_ a: String?, _ b: String) -> Bool { a.map { $0.utf8.elementsEqual(b.utf8) } ?? false }

    /// Bytes outside printable ASCII as \xNN, for messages.
    private func shown(_ text: String?) -> String {
        guard let text else { return "-" }
        return text.utf8.map { $0 >= 0x20 && $0 < 0x7F ? String(UnicodeScalar($0)) : String(format: "\\x%02x", $0) }.joined()
    }

    private func settled(_ controller: BrowserWindowController) async -> Bool {
        await eventually { !controller.isBusy && controller.isWatchingFolder }
    }

    /// An offscreen window on `url`, listed and watched.
    private func window(_ store: FolderSettingsStore, at url: URL) async throws -> BrowserWindowController {
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        #expect(controller.navigate(to: url))
        #expect(await settled(controller))
        return controller
    }

    /// The window shows the folder with the key `key`, byte for byte, watched.
    private func shows(_ controller: BrowserWindowController, key: String) async -> Bool {
        await eventually { sameBytes(controller.folder?.key.path, key) && !controller.isBusy && controller.isWatchingFolder }
    }

    private func waitUntilIdle(_ controller: BrowserWindowController) async {
        try? await Task.sleep(for: .milliseconds(20))
        _ = await eventually(within: 10) { !controller.isBusy }
    }

    // MARK: One spelling per folder

    /// A folder made as this Mac's apps make names (composed), a choice stored for it, the stick
    /// taken out and put back, and another process the first to look, in upper case and
    /// composed. The kernel then spells the folder as that process did (`realpath`, and so the
    /// folder's URL); its key is the bytes its parents' listings give, as in the first session,
    /// and the choice is found. Keyed by what `realpath` gave, the folder had another key in
    /// the second session, and showed the defaults [known/names, `casekey.sh`].
    @Test(arguments: RealVolumeTests.all)
    func keyIsTheListedNameOnARealVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let made = "t/Photos/\u{C9}t\u{E9}"
            // FAT and exFAT list a composed name decomposed, and keep the case it was made in.
            let listed = "t/Photos/E\u{301}te\u{301}"
            volume.makeFolders("t", "t/Photos", made)
            #expect(volume.listedFolders(in: "t") == [bytes("Photos")])
            #expect(volume.listedFolders(in: "t/Photos") == [bytes("E\u{301}te\u{301}")])
            let inode = try volume.inode(made)

            let store = try FolderSettingsStore(databaseURL: nil)
            let first = try volume.identity(made)
            #expect(first.keyedByListing)
            #expect(!first.supportsPersistentIDs)
            #expect(sameBytes(first.key.path, listed), "\(shown(first.key.path))")
            // Made composed, the folder is spelled so by the kernel in this session.
            #expect(sameBytes(first.foundPath, made), "\(shown(first.foundPath))")
            store.update(first) { $0.sortKey = .size }

            try await volume.reattach()
            let looked = "T/PHOTOS/\u{C9}T\u{C9}"
            #expect(lookedUpByAnotherProcess(volume.path + "/" + looked))
            let second = try volume.identity(made)
            #expect(second.inode == inode)
            #expect(sameBytes(second.key.path, listed), "\(shown(second.key.path))")
            // The URL and what `realpath` gave keep the first lookup's spelling: the URL spells
            // it as every file URL spells a name (decomposed), `foundPath` byte for byte. (Another
            // spelling here means that something else looked before the other process did. The
            // key above must hold either way.)
            #expect(sameBytes(second.foundPath, looked), "\(shown(second.foundPath))")
            #expect(second.path == FolderIdentity.fileSystemPath(volume.url(looked)), "\(shown(second.path))")
            #expect(second.url.deletingLastPathComponent().lastPathComponent == "PHOTOS")
            #expect(store.overrides(for: second).sortKey == .size)
            #expect(store.storedFolderCount == 1)
        }
    }

    /// A rename that only changes the case, seen by a window: of the folder above the shown one
    /// (Photos renamed PHOTOS under a window on Photos/a), then of the shown folder itself. The
    /// listed name changes, so the key does: the window follows, and the rows go to the new
    /// keys with their marks (the folders read them through their own identities).
    ///
    /// A guard: a respelling seen was followed before keys were spelled by the listings.
    @Test(arguments: RealVolumeTests.all)
    func caseOnlyRenameSeenIsFollowedOnARealVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("t", "t/Photos", "t/Photos/a")
            let store = try FolderSettingsStore(databaseURL: nil)
            store.update(try volume.identity("t/Photos")) { $0.sortKey = .size }
            let controller = try await window(store, at: volume.url("t/Photos/a"))
            defer { controller.close() }
            controller.userChanged { $0.textSize = 11 }
            #expect(controller.heldForTesting.above.map(\.key) == ["t/Photos", "t"])

            volume.rename("t/Photos", "t/PHOTOS")
            #expect(volume.listedFolders(in: "t") == [bytes("PHOTOS")])
            controller.folderMayHaveChangedForTesting()
            #expect(await shows(controller, key: "t/PHOTOS/a"), "\(shown(controller.folder?.key.path))")
            #expect(store.overrides(for: try volume.identity("t/PHOTOS")).sortKey == .size)
            #expect(store.overrides(for: try volume.identity("t/PHOTOS/a")).textSize == 11)
            #expect(try volume.row(store, "t/Photos").isEmpty)
            #expect(try volume.row(store, "t/Photos/a").isEmpty)
            #expect(store.storedFolderCount == 2)

            volume.rename("t/PHOTOS/a", "t/PHOTOS/A")
            controller.folderMayHaveChangedForTesting()
            #expect(await shows(controller, key: "t/PHOTOS/A"), "\(shown(controller.folder?.key.path))")
            #expect(controller.fileArea.settings.textSize == 11)
            #expect(store.overrides(for: try volume.identity("t/PHOTOS/A")).textSize == 11)
            #expect(try volume.row(store, "t/PHOTOS/a").isEmpty)
            #expect(store.overrides(for: try volume.identity("t/PHOTOS")).sortKey == .size)
            #expect(store.storedFolderCount == 2)
        }
    }

    /// FAT lets two folders be made whose names its listing spells with the same bytes: ";x"
    /// and "\u{37E}x" (the Greek question mark, which decomposes to a semicolon). The listed
    /// name opens the first only. So the first is keyed by the listed name, and the second
    /// keeps the bytes it was given, in every session and whichever was looked up first: never
    /// one key for two folders. The app's file URLs spell names decomposed, so the app itself
    /// reaches the first folder only, as before.
    ///
    /// A guard: keyed by what `realpath` gave, the two had two keys too. It fails if a listed
    /// name is used without checking that it opens the folder (both then get ";x").
    @Test(arguments: RealVolumeTests.fat)
    func foldersListedAlikeKeepTwoKeysOnARealVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let semicolon = "t/;x"
            let greek = "t/\u{37E}x"
            volume.makeFolders("t", semicolon, greek)
            let first = try volume.inode(semicolon)
            let second = try volume.inode(greek)
            try #require(first != second, "FAT took the two names for one folder")
            #expect(volume.listedFolders(in: "t") == [bytes(";x"), bytes(";x")])

            @MainActor func keys() -> [String] {
                [semicolon, greek].map { FolderSpelling.keyPath(ofRelative: $0, belowMount: volume.path) }
            }
            @MainActor func check(_ session: String) throws {
                let found = keys()
                #expect(sameBytes(found[0], semicolon), "\(session): \(shown(found[0]))")
                #expect(sameBytes(found[1], greek), "\(session): \(shown(found[1]))")
                // What the app reaches through a file URL, whichever spelling it was given.
                for spelling in [semicolon, greek] {
                    let identity = try volume.identity(spelling)
                    #expect(identity.inode == first, "\(session)")
                    #expect(sameBytes(identity.key.path, semicolon), "\(session): \(shown(identity.key.path))")
                }
            }
            try check("made")
            // Put back, the second looked up first; then again, the first looked up first.
            try await volume.reattach()
            #expect(try volume.inode(greek) == second)
            try check("second first")
            try await volume.reattach()
            #expect(try volume.inode(semicolon) == first)
            try check("first first")
        }
    }

    /// FAT ignores case for ASCII and Latin-1 only: "фото" and "ФОТО" are two folders there.
    /// Each has its own key, the bytes its listing gives, and its own choices, also after the
    /// stick was put back and another process looked at both. A key folded for case would give
    /// one of them the other's choices.
    ///
    /// The two keys are a guard: keyed by what `realpath` gave, the two had two keys too. But
    /// those keys took the other process's spelling of the folder above ("T"), and the choices
    /// were not found after the stick was put back: without the listed spelling this fails there.
    @Test(arguments: RealVolumeTests.fat)
    func cyrillicCaseIsTwoFoldersOnFAT(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let lower = "t/\u{444}\u{43E}\u{442}\u{43E}"
            let upper = "t/\u{424}\u{41E}\u{422}\u{41E}"
            volume.makeFolders("t", lower, upper)
            try #require(try volume.inode(lower) != (try volume.inode(upper)), "FAT took the two names for one folder")
            let store = try FolderSettingsStore(databaseURL: nil)
            store.update(try volume.identity(lower)) { $0.textSize = 11 }
            store.update(try volume.identity(upper)) { $0.textSize = 15 }

            @MainActor func check(_ session: String) throws {
                let small = try volume.identity(lower)
                let large = try volume.identity(upper)
                #expect(small.inode != large.inode, "\(session)")
                #expect(sameBytes(small.key.path, lower), "\(session): \(shown(small.key.path))")
                #expect(sameBytes(large.key.path, upper), "\(session): \(shown(large.key.path))")
                #expect(store.overrides(for: small).textSize == 11, "\(session)")
                #expect(store.overrides(for: large).textSize == 15, "\(session)")
            }
            try check("made")
            try await volume.reattach()
            #expect(lookedUpByAnotherProcess(volume.path + "/T/" + String(upper.dropFirst(2))))
            #expect(lookedUpByAnotherProcess(volume.path + "/T/" + String(lower.dropFirst(2))))
            try check("put back")
            #expect(store.storedFolderCount == 2)
        }
    }

    /// A volume taken out and another put in at the same mount point, with no window on either:
    /// "Photos" on the first, "PHOTOS" on the second, the same folder as far as device number
    /// and inodes tell (two copies of one image, a folder made on each). The names remembered
    /// for keys are remembered by device and inode: the app forgets them when it is told of a
    /// mount or an unmount, and the second volume's folder is keyed as its own listing spells
    /// it. This test does not forget them itself (`attach(forgetting: false)`).
    @Test(arguments: RealVolumeTests.all)
    func otherVolumeAtTheSameMountPointGetsItsOwnSpelling(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let one = try volumes.volume("one")
            let other = try volumes.volume("other")
            try one.attach()
            one.makeFolders("t", "t/Photos")
            one.detach()
            try other.attach()
            other.makeFolders("t", "t/PHOTOS")
            other.detach()

            try one.attach()
            let first = try one.identity("t/Photos")
            #expect(sameBytes(first.key.path, "t/Photos"), "\(shown(first.key.path))")
            let device = one.device
            one.detach()

            try other.attach(forgetting: false)
            #expect(other.path == one.path)
            // Looked up as the first volume spelled it: the kernel then spells it so too.
            let atOnce = try other.identity("t/Photos")
            print(
                "informational: device \(device) -> \(other.device), inode \(first.inode) -> \(atOnce.inode), "
                    + "key at once \(shown(atOnce.key.path))")
            #expect(
                await eventually(within: 10) { sameBytes((try? other.identity("t/Photos"))?.key.path, "t/PHOTOS") },
                "\(shown((try? other.identity("t/Photos"))?.key.path))")
        }
    }

    // MARK: A row remembers its folder

    /// `hbackinu.sh` in one process: a window on P/a only. P renamed Q (the window follows), a
    /// new P made, and Q/b moved back into it, b held by no window: b's row went to Q/b with
    /// P's, and nobody saw b leave. A folder made later at Q/b is another folder: it is refused
    /// b's row and shows the defaults. Given by path alone, it showed b's text size. The moved
    /// b shows the defaults too (not fixed: nothing told where it went), and the rows stay.
    @Test(arguments: RealVolumeTests.all)
    func rowOfASubfolderMovedBackUnseenIsNotGivenToANewOne(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("t", "t/P", "t/P/a", "t/P/b", "t/P/c")
            let store = try FolderSettingsStore(databaseURL: nil)
            store.update(try volume.identity("t/P")) { $0.sortKey = .size }
            store.update(try volume.identity("t/P/a")) { $0.textSize = 11 }
            store.update(try volume.identity("t/P/b")) { $0.textSize = 15 }
            store.update(try volume.identity("t/P/c")) { $0.textSize = 13 }
            let b = try volume.inode("t/P/b")
            let controller = try await window(store, at: volume.url("t/P/a"))
            defer { controller.close() }

            volume.rename("t/P", "t/Q")
            controller.folderMayHaveChangedForTesting()
            #expect(await shows(controller, key: "t/Q/a"), "\(shown(controller.folder?.key.path))")
            volume.makeFolders("t/P")
            volume.rename("t/Q/b", "t/P/b")
            controller.folderMayHaveChangedForTesting()
            await waitUntilIdle(controller)
            volume.makeFolders("t/Q/b")
            #expect(try volume.inode("t/P/b") == b)
            try #require(try volume.inode("t/Q/b") != b)

            #expect(store.overrides(for: try volume.identity("t/Q/b")).isEmpty)
            #expect(store.overrides(for: try volume.identity("t/P/b")).isEmpty)
            // Through windows, as the script looks.
            let other = try await window(store, at: volume.url("t/Q/b"))
            defer { other.close() }
            #expect(other.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
            #expect(other.navigate(to: volume.url("t/P/b")))
            #expect(await settled(other))
            #expect(other.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
            // The four rows are where the rename took them, as they were.
            #expect(try volume.row(store, "t/Q").sortKey == .size)
            #expect(try volume.row(store, "t/Q/a").textSize == 11)
            #expect(try volume.row(store, "t/Q/b").textSize == 15)
            #expect(try volume.row(store, "t/Q/c").textSize == 13)
            #expect(store.storedFolderCount == 4)
            // Q, which the window holds above its folder, and the shown folder keep theirs.
            #expect(store.overrides(for: try volume.identity("t/Q")).sortKey == .size)
            #expect(controller.fileArea.settings.textSize == 11)
        }
    }

    /// Not in the design's list. exFAT lets a second folder be made that its listing spells with
    /// the bytes of the first: "\u{3AC}x", then, in another mount session, "\u{1F71}x" (both
    /// listed "\u{3B1}\u{301}x"). In the session the second is made in, every spelling reaches
    /// the second; once the stick is put back, every spelling reaches the first. So the two
    /// have one key, in different sessions [WP2; WP7, `mxspike-wp7-twins.sh`]. A row made for
    /// the first remembers its inode: the second is refused it and shows the defaults, and the
    /// first has it again in the next session. Given by path alone, the second showed the
    /// first one's choices.
    ///
    /// A row without a mark (an older build's) is the next test's.
    @Test(arguments: ["MX_EXFAT_IMAGE"])
    func foldersListedAlikeOnExFATNeverShareAMarkedRow(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let older = "t/\u{3AC}x"
            let newer = "t/\u{1F71}x"
            let listed = "t/\u{3B1}\u{301}x"
            volume.makeFolders("t", older)
            let first = try volume.inode(older)
            let store = try FolderSettingsStore(databaseURL: nil)
            let made = try volume.identity(older)
            #expect(made.inode == first)
            #expect(sameBytes(made.key.path, listed), "\(shown(made.key.path))")
            store.update(made) { $0.textSize = 15 }

            // Put back: the other spelling, the first looked up in the session, misses the folder.
            try await volume.reattach()
            try #require(Darwin.mkdir(volume.path + "/" + newer, 0o755) == 0, "exFAT took the two names for one folder: errno \(errno)")
            let second = try volume.inode(newer)
            try #require(second != first, "exFAT took the two names for one folder")
            #expect(volume.listedFolders(in: "t") == [bytes("\u{3B1}\u{301}x"), bytes("\u{3B1}\u{301}x")])
            let twin = try volume.identity(newer)
            #expect(twin.inode == second)
            #expect(sameBytes(twin.key.path, listed), "\(shown(twin.key.path))")
            #expect(store.overrides(for: twin).isEmpty)
            let controller = try await window(store, at: volume.url(newer))
            #expect(controller.folder?.inode == second)
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
            controller.close()
            #expect(try volume.row(store, listed).textSize == 15)

            // Put back again: every spelling reaches the first folder, and its row is its own.
            try await volume.reattach()
            let again = try volume.identity(older)
            try #require(again.inode == first)
            #expect(try volume.inode(newer) == first)
            #expect(sameBytes(again.key.path, listed), "\(shown(again.key.path))")
            #expect(store.overrides(for: again).textSize == 15)
            #expect(store.storedFolderCount == 1)
        }
    }

    /// Not in the design's list (rule B14 of its addendum). Two pairs of folders listed alike on
    /// exFAT, as above, and for each first folder a row without a mark, as a build from before
    /// schema 5 stored it: under the path `realpath` gave. For "\u{3AC}x" that is the composed
    /// spelling, not the key (the row is one found under another spelling); for
    /// "\u{915}\u{93C}x" it is the key itself. A row without a mark was given by path: the
    /// second folders, made after the stick was put back, showed the first folders' choices,
    /// and the rows became theirs [WP7, `mxspike-wp7-twins.sh old`]. A folder listed alike is
    /// never given such a row: the second folders show the defaults, and so do the first ones
    /// in the next session (neither can show that the row is its own: a loss, never another
    /// folder's settings). Reading changes no row. A choice made in one of them replaces the
    /// row at its key and marks it.
    @Test(arguments: ["MX_EXFAT_IMAGE"])
    func foldersListedAlikeOnExFATAreNeverGivenARowWithoutAMark(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            // The first folder as made, the second, and the bytes the listing gives both.
            let pairs = [
                (older: "t/\u{3AC}x", newer: "t/\u{1F71}x", listed: "t/\u{3B1}\u{301}x"),
                (older: "t/\u{915}\u{93C}x", newer: "t/\u{958}x", listed: "t/\u{915}\u{93C}x"),
            ]
            volume.makeFolders("t", pairs[0].older, pairs[1].older)
            let first = try pairs.map { try volume.inode($0.older) }
            for pair in pairs {
                let key = try volume.identity(pair.older).key.path
                #expect(sameBytes(key, pair.listed), "\(shown(key))")
            }

            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            let root = try volume.identity("")
            // Written through identities built without looking: rows without a mark, at these bytes.
            @MainActor func before5(_ path: String) -> FolderIdentity {
                FolderIdentity(
                    key: FolderKey(volume: root.key.volume, path: path), url: volume.url(path), inode: 0,
                    volumeRootPath: root.volumeRootPath, supportsPersistentIDs: false)
            }
            store.update(before5(pairs[0].older)) { $0.sortKey = .size }
            store.update(before5(pairs[1].older)) { $0.textSize = 15 }
            #expect(try storedMarks(in: database) == [StoredMark(pairs[0].older, nil), StoredMark(pairs[1].older, nil)])
            let before = try storedRows(in: database)
            store.discardCache()

            // Put back: the other spellings, the first looked up in the session, miss the folders.
            try await volume.reattach()
            for pair in pairs {
                try #require(
                    Darwin.mkdir(volume.path + "/" + pair.newer, 0o755) == 0,
                    "exFAT took the two names for one folder: errno \(errno)")
            }
            let second = try pairs.map { try volume.inode($0.newer) }
            try #require(second[0] != first[0] && second[1] != first[1], "exFAT took the two names for one folder")
            let names = volume.listedFolders(in: "t")
            for pair in pairs {
                #expect(names.filter { $0 == bytes(String(pair.listed.dropFirst(2))) }.count == 2, "\(shown(pair.listed))")
            }
            for (pair, inode) in zip(pairs, second) {
                let twin = try volume.identity(pair.newer)
                #expect(twin.inode == inode)
                #expect(sameBytes(twin.key.path, pair.listed), "\(shown(twin.key.path))")
                #expect(twin.isListedAlike)
                #expect(store.overrides(for: twin).isEmpty, "\(shown(pair.newer))")
                let controller = try await window(store, at: volume.url(pair.newer))
                #expect(controller.folder?.inode == inode)
                #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
                #expect(controller.fileArea.settings.sortKey == store.defaultSettings(for: .list).sortKey)
                controller.close()
            }
            #expect(try storedRows(in: database) == before)

            // Put back again: every spelling reaches the first folders.
            try await volume.reattach()
            for (pair, inode) in zip(pairs, first) {
                let again = try volume.identity(pair.older)
                try #require(again.inode == inode)
                #expect(sameBytes(again.key.path, pair.listed), "\(shown(again.key.path))")
                #expect(again.isListedAlike)
                #expect(store.overrides(for: again).isEmpty, "\(shown(pair.older))")
            }
            #expect(try storedRows(in: database) == before)

            // A choice made there: the row at the key holds it alone, and is this folder's.
            store.update(try volume.identity(pairs[1].older)) { $0.iconSize = 32 }
            var own = FolderViewOverrides()
            own.iconSize = 32
            #expect(try volume.row(store, pairs[1].listed) == own)
            #expect(try storedMarks(in: database) == [StoredMark(pairs[0].older, nil), StoredMark(pairs[1].listed, first[1])])
        }
    }

    /// Not in the design's list (rule B14c of its addendum). Apply to Subfolders from the
    /// folder that holds two folders listed alike, in the session the second was made in: both
    /// entries lead to the second folder then, and to its subfolder. The rows without a mark at
    /// their keys were stored for the first folder and its subfolder. Apply merged its options
    /// into them, so the second folder took the first one's window size, and the rows became
    /// its own. The scan tells from the listing it reads that the name is carried by two
    /// folders: Apply removes those rows (kept for undo) and gives the second folder and its
    /// subfolder rows of their own. Undo brings the rows back as they were; a redo leaves them.
    /// The folder listed once takes Apply's options into its row without a mark, as before.
    @Test(arguments: ["MX_EXFAT_IMAGE"])
    func applyGivesFoldersListedAlikeNothingOfARowWithoutAMarkOnExFAT(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            // Listed with the bytes it was made with: its key.
            let older = "t/\u{915}\u{93C}x"
            let newer = "t/\u{958}x"
            volume.makeFolders("t", older, older + "/in", "t/plain")
            let first = try volume.inode(older)

            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            let root = try volume.identity("")
            // Written through identities built without looking: rows without a mark.
            @MainActor func before5(_ path: String) -> FolderIdentity {
                FolderIdentity(
                    key: FolderKey(volume: root.key.volume, path: path), url: volume.url(path), inode: 0,
                    volumeRootPath: root.volumeRootPath, supportsPersistentIDs: false)
            }
            store.update(before5(older)) {
                $0.textSize = 15
                $0.windowWidth = 640
            }
            store.update(before5(older + "/in")) { $0.windowWidth = 700 }
            store.update(before5("t/plain")) { $0.windowWidth = 800 }
            store.discardCache()

            try await volume.reattach()
            try #require(Darwin.mkdir(volume.path + "/" + newer, 0o755) == 0, "exFAT took the two names for one folder: errno \(errno)")
            volume.makeFolders(newer + "/in")
            let second = try volume.inode(newer)
            try #require(second != first, "exFAT took the two names for one folder")
            let secondIn = try volume.inode(newer + "/in")
            let plain = try volume.inode("t/plain")
            let top = try volume.inode("t")

            let controller = try await window(store, at: volume.url("t"))
            defer { controller.close() }
            controller.userChanged { $0.sortKey = .size }
            let applied = store.overrides(for: try volume.identity("t")).viewOptions
            guard case .applied(let record) = await controller.applyViewOptionsToSubfolders(answer: true) else {
                Issue.record("Apply did not run")
                return
            }
            await waitUntilIdle(controller)
            // Each of the two entries is a target, and so is what each holds.
            let alike = record.targets.filter(\.listedAlike).map { StoredMark($0.path, $0.madeFor) }
            #expect(
                alike.sorted { $0.path.lexicographicallyPrecedes($1.path) } == [
                    StoredMark(older, second), StoredMark(older, second), StoredMark(older + "/in", secondIn),
                    StoredMark(older + "/in", secondIn),
                ])
            #expect(record.targets.filter { !$0.listedAlike }.map(\.path) == ["t/plain"])
            #expect(record.settled == 2)
            // B15j: kept for Undo as owner unknown, not as rows without a mark.
            #expect(record.deleted.allSatisfy { $0.madeFor == UInt64.max })
            let marked = [
                StoredMark("t", top), StoredMark("t/plain", plain), StoredMark(older, second),
                StoredMark(older + "/in", secondIn),
            ]
            #expect(try storedMarks(in: database) == marked)
            // Nothing of the first folder's rows: no text size, no window size.
            #expect(try volume.row(store, older) == applied)
            #expect(try volume.row(store, older + "/in") == applied)
            var merged = applied
            merged.windowWidth = 800
            #expect(try volume.row(store, "t/plain") == merged)
            #expect(store.overrides(for: try volume.identity(newer)) == applied)

            try await store.revert(record)
            let undone = [
                StoredMark("t", top), StoredMark("t/plain", plain), StoredMark(older, UInt64.max),
                StoredMark(older + "/in", UInt64.max),
            ]
            #expect(try storedMarks(in: database) == undone)
            var olderRow = FolderViewOverrides()
            olderRow.textSize = 15
            olderRow.windowWidth = 640
            #expect(try volume.row(store, older) == olderRow)
            #expect(try volume.row(store, older + "/in").windowWidth == 700)
            #expect(store.overrides(for: try volume.identity(newer)).isEmpty)

            let redone = try await store.reapply(record)
            #expect(redone.settled == 0 && redone.deleted.isEmpty && redone.inserted.isEmpty)
            #expect(try storedMarks(in: database) == undone)
            #expect(try volume.row(store, older) == olderRow)
            #expect(try volume.row(store, older + "/in").windowWidth == 700)
            #expect(try volume.row(store, "t/plain") == merged)
        }
    }

    /// Apply to Subfolders from a window on a folder made composed: every row is at the bytes
    /// the listings give (the window's own key and each subfolder's, which the scan builds from
    /// that key and the names it lists), and remembers its folder's inode. After the stick was
    /// put back and another process looked first, in upper case and composed, every subfolder
    /// reads Apply's options through its own identity, and a second Apply finds each row its
    /// target's own: nothing to write, nothing to settle. Keyed by what the kernel gave, the
    /// rows were stored composed and found by no folder in the second session [known/names,
    /// `applynfc4.sh`].
    @Test(arguments: RealVolumeTests.all)
    func applyRecordsTheListedInodesOnARealVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let p = "t/P\u{E9}"
            let ete = "\u{C9}t\u{E9}"
            let made = [p + "/a", p + "/" + ete, p + "/" + ete + "/c", p + "/Photos"]
            volume.makeFolders("t", p)
            for folder in made { volume.makeFolders(folder) }
            let listedP = "t/Pe\u{301}"
            let listedEte = "E\u{301}te\u{301}"
            let listed = [listedP + "/a", listedP + "/" + listedEte, listedP + "/" + listedEte + "/c", listedP + "/Photos"]
            var expected = [StoredMark(listedP, try volume.inode(p))]
            for (folder, key) in zip(made, listed) { expected.append(StoredMark(key, try volume.inode(folder))) }
            expected.sort { $0.path.lexicographicallyPrecedes($1.path) }
            let database = volumes.file("settings.sqlite")

            do {
                let store = try FolderSettingsStore(databaseURL: database)
                defer { store.close() }
                let controller = try await window(store, at: volume.url(p))
                defer { controller.close() }
                #expect(sameBytes(controller.folder?.key.path, listedP), "\(shown(controller.folder?.key.path))")
                controller.userChanged { $0.sortKey = .size }
                guard case .applied(let record) = await controller.applyViewOptionsToSubfolders(answer: true) else {
                    Issue.record("Apply did not run")
                    return
                }
                await waitUntilIdle(controller)
                #expect(record.inserted.count == made.count)
                #expect(
                    record.targets.map { StoredMark($0.path, $0.madeFor) }.sorted { $0.path.lexicographicallyPrecedes($1.path) }
                        == Array(expected.dropFirst()))
                #expect(record.targets.allSatisfy { $0.inode == nil })
                #expect(try storedMarks(in: database) == expected)
                for folder in made { #expect(store.overrides(for: try volume.identity(folder)).sortKey == .size, "\(folder)") }
            }

            try await volume.reattach()
            for looked in ["T/P\u{C9}/A", "T/P\u{C9}/\u{C9}T\u{C9}/C", "T/P\u{C9}/PHOTOS"] {
                #expect(lookedUpByAnotherProcess(volume.path + "/" + looked), "\(looked)")
            }
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            // The kernel spells the folders as the other process did (if not, something else
            // looked before it did); their keys are the same either way.
            let found = try volume.identity(made[1]).foundPath
            #expect(sameBytes(found, "T/P\u{C9}/\u{C9}T\u{C9}"), "\(shown(found))")
            for (folder, key) in zip(made, listed) {
                let identity = try volume.identity(folder)
                #expect(sameBytes(identity.key.path, key), "\(shown(identity.key.path))")
                #expect(store.overrides(for: identity).sortKey == .size, "\(folder)")
            }
            let controller = try await window(store, at: volume.url(p))
            defer { controller.close() }
            #expect(controller.fileArea.settings.sortKey == .size)
            guard case .applied(let record) = await controller.applyViewOptionsToSubfolders(answer: true) else {
                Issue.record("The second Apply did not run")
                return
            }
            await waitUntilIdle(controller)
            #expect(record.inserted.isEmpty)
            #expect(record.replaced.isEmpty)
            #expect(record.deleted.isEmpty)
            #expect(record.settled == 0)
            #expect(record.targets.count == made.count)
            #expect(try storedMarks(in: database) == expected)
        }
    }

    /// A folder removed and made again while a window shows it ("shown": X), or holds it above
    /// the folder it shows ("above": X above X/sub, both made again). To the user it is the
    /// same folder, and it keeps its choices, as it did when a row was given by path alone. The
    /// window saw the deletion (its kqueue) and told the store, which gave the rows by path
    /// again; the folder made again is shown as the folder it is, and the rows become its own.
    /// exFAT gives the folder made again another inode: there this passes only because the mark
    /// was cleared, and not written back through the window's identity of the folder that is
    /// gone. FAT gives it the old inode back when nothing was written in between.
    @Test(arguments: RealVolumeTests.all, ["shown", "above"])
    func folderRemovedAndMadeAgainWhileShownKeepsItsChoicesOnARealVolume(image variable: String, held: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("t", "t/X", "t/X/sub")
            let store = try FolderSettingsStore(databaseURL: nil)
            let place = held == "shown" ? "t/X" : "t/X/sub"
            let controller = try await window(store, at: volume.url(place))
            defer { controller.close() }
            controller.userChanged { $0.textSize = 15 }
            if held == "above" { store.update(try volume.identity("t/X")) { $0.sortKey = .size } }
            let before = try volume.inode(place)

            try volume.remove("t/X")
            volume.makeFolders("t/X", "t/X/sub")
            let after = try volume.inode(place)
            print("informational: \(held), inode \(before) -> \(after)")
            controller.folderMayHaveChangedForTesting()
            #expect(
                await eventually {
                    controller.folder?.inode == after && sameBytes(controller.folder?.key.path, place) && !controller.isBusy
                        && controller.isWatchingFolder
                }, "\(controller.folder?.inode ?? 0) \(shown(controller.folder?.key.path))")

            #expect(controller.fileArea.settings.textSize == 15)
            #expect(store.overrides(for: try volume.identity(place)).textSize == 15)
            if held == "above" { #expect(store.overrides(for: try volume.identity("t/X")).sortKey == .size) }
            #expect(store.storedFolderCount == (held == "shown" ? 1 : 2))
            // The row is the new folder's own now: a choice made in it is kept with it.
            controller.userChanged { $0.iconSize = 32 }
            let own = store.overrides(for: try volume.identity(place))
            #expect(own.textSize == 15)
            #expect(own.iconSize == 32)
        }
    }

    // MARK: Two volumes with one serial

    /// Two copies of one FAT image mounted at once, as two sticks cloned from one. The kernel
    /// gives the second a random UUID, new at every mount: keyed by it, the second showed the
    /// defaults and lost what was chosen on it. It is keyed by the UUID made from its serial
    /// (DiskArbitration's), the first one's key: the two share their settings where path and
    /// inode agree, and what is chosen on the second is there when it is mounted alone. The
    /// size service still knows each by the kernel's UUID (`sizeVolume`): one state per mount.
    @Test(arguments: RealVolumeTests.fat)
    func secondVolumeWithTheSameSerialSharesTheKeyAndKeepsItsOwnSizeVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let one = try volumes.volume("one", mountedAt: "one")
            try one.attach()
            one.makeFolders("t", "t/P")
            one.detach()
            let two = try volumes.volume("two", copying: one, mountedAt: "two")
            try one.attach()
            try two.attach()

            let first = try one.identity("t/P")
            let second = try two.identity("t/P")
            let kernelOne = try #require(one.kernelUUID)
            let kernelTwo = try #require(two.kernelUUID)
            print("informational: kernel \(kernelOne) and \(kernelTwo), keys \(first.key.volume) and \(second.key.volume)")
            try #require(VolumeUUIDSource.isRandom(kernelTwo), "the second volume has the kernel's stable UUID")
            #expect(second.key.volume == first.key.volume)
            #expect(!VolumeUUIDSource.isRandom(second.key.volume))
            #expect(second.mountVolume == kernelTwo)
            #expect(second.sizeVolume == kernelTwo)
            #expect(first.sizeVolume == kernelOne)
            #expect(first.sizeVolume != second.sizeVolume)
            #expect(first.volumeRootPath != second.volumeRootPath)
            #expect(first.inode == second.inode)

            let store = try FolderSettingsStore(databaseURL: nil)
            store.update(first) { $0.sortKey = .size }
            #expect(store.overrides(for: second).sortKey == .size)
            store.update(second) { $0.textSize = 12 }

            // The second one alone, later: the same key, and what was chosen on it.
            one.detach()
            two.detach()
            try two.attach()
            let alone = try two.identity("t/P")
            #expect(alone.key.volume == first.key.volume)
            #expect(alone.sizeVolume == two.kernelUUID)
            #expect(store.overrides(for: alone).textSize == 12)
            #expect(store.overrides(for: alone).sortKey == .size)
            #expect(store.storedFolderCount == 1)
        }
    }

    // MARK: A pair listed alike broken (B15), a folder given its first item (B16)

    private let older = "t/\u{3AC}x"
    private let newer = "t/\u{1F71}x"
    /// The bytes the listing gives both.
    private let twinKey = "t/\u{3B1}\u{301}x"

    /// A folder at the key `path` as a build from before schema 5 knew it: its rows have no mark.
    private func before5(_ path: String, on volume: RealVolume) throws -> FolderIdentity {
        let root = try volume.identity("")
        return FolderIdentity(
            key: FolderKey(volume: root.key.volume, path: path), url: volume.url(path), inode: 0,
            volumeRootPath: root.volumeRootPath, supportsPersistentIDs: false)
    }

    /// Session 1: the first of two folders, with a subfolder, and rows without a mark at their
    /// keys (or under `spelling`: a build from before the listed spelling keyed them by what
    /// `realpath` gave), as a build from before schema 5 stored them. Session 2 (the stick put
    /// back): the second folder, listed alike with the first; every spelling reaches it.
    private func makeTwins(
        on volume: RealVolume, in store: FolderSettingsStore, under spelling: String? = nil
    ) async throws -> (first: UInt64, second: UInt64) {
        volume.makeFolders("t", older, older + "/sub")
        let first = try volume.inode(older)
        let key = spelling ?? twinKey
        store.update(try before5(key, on: volume)) { $0.textSize = 15 }
        store.update(try before5(key + "/sub", on: volume)) { $0.sortKey = .size }
        store.discardCache()
        try await volume.reattach()
        try #require(Darwin.mkdir(volume.path + "/" + newer, 0o755) == 0, "exFAT took the two names for one folder: errno \(errno)")
        let second = try volume.inode(newer)
        try #require(second != first, "exFAT took the two names for one folder")
        return (first, second)
    }

    /// The window shows the twin with inode `twin`, at the key, watched.
    private func showsTwin(_ controller: BrowserWindowController, _ twin: UInt64) async -> Bool {
        await eventually {
            controller.folder?.inode == twin && sameBytes(controller.folder?.key.path, twinKey) && !controller.isBusy
                && controller.isWatchingFolder
        }
    }

    /// The rows the twins were made with, marked "owner unknown".
    private var ownerUnknown: [StoredMark] { [StoredMark(twinKey, UInt64.max), StoredMark(twinKey + "/sub", UInt64.max)] }

    /// Rule B15 (verify F1, measured with the Release build: `mxspike-twinmove.sh`). The second
    /// of two folders listed alike, refused the rows without a mark at their key (B14), is
    /// renamed while its window shows it. The rows stay, owner unknown: the second does not
    /// take them to its new place, and the first, listed alone at the key now, is not given
    /// them either.
    @Test(arguments: ["MX_EXFAT_IMAGE"])
    func secondOfTwoListedAlikeRenamedUnderItsWindowTakesNothingOnARealVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            let (first, second) = try await makeTwins(on: volume, in: store)
            let controller = try await window(store, at: volume.url(newer))
            defer { controller.close() }
            #expect(controller.folder?.inode == second)
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)

            volume.rename(newer, "t/y")
            controller.folderMayHaveChangedForTesting()
            // Every spelling of the key reaches the first again. As on other volumes, the window
            // shows the folder now at its folder's old path: the first, with the defaults.
            #expect(await showsTwin(controller, first), "\(shown(controller.folder?.key.path))")
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
            #expect(store.overrides(for: try volume.identity("t/y")).isEmpty)
            #expect(try storedMarks(in: database) == ownerUnknown)
            let left = try volume.identity(older)
            print("informational: the name left reaches inode \(left.inode) (first \(first), second \(second))")
            #expect(store.overrides(for: left).isEmpty)
            #expect(store.overrides(for: try volume.identity(older + "/sub")).isEmpty)
            #expect(try storedMarks(in: database) == ownerUnknown)
        }
    }

    /// The first of two folders listed alike renamed while its window shows it (session 3:
    /// every spelling reaches the first). The second, left at the key and listed alone there,
    /// is not given the rows; nor is the first at its new place.
    @Test(arguments: ["MX_EXFAT_IMAGE"])
    func firstOfTwoListedAlikeRenamedUnderItsWindowLeavesNothingOnARealVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            let (first, second) = try await makeTwins(on: volume, in: store)
            try await volume.reattach()
            let controller = try await window(store, at: volume.url(older))
            defer { controller.close() }
            try #require(controller.folder?.inode == first, "the first folder is not reached")

            volume.rename(older, "t/y")
            controller.folderMayHaveChangedForTesting()
            await waitUntilIdle(controller)
            #expect(try storedMarks(in: database) == ownerUnknown)
            #expect(store.overrides(for: try volume.identity("t/y")).isEmpty)
            #expect(store.overrides(for: try volume.identity("t/y/sub")).isEmpty)
            let left = try volume.identity(newer)
            #expect(left.inode == second)
            #expect(store.overrides(for: left).isEmpty)
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
            #expect(try storedMarks(in: database) == ownerUnknown)
        }
    }

    /// The second of two folders listed alike deleted while its window shows it. B9 clears no
    /// mark, and the rows without one become owner unknown: the first, listed alone now, is
    /// given none of them.
    @Test(arguments: ["MX_EXFAT_IMAGE"])
    func oneOfTwoListedAlikeDeletedWhileShownLeavesTheRowsToNeitherOnARealVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            let (first, second) = try await makeTwins(on: volume, in: store)
            let controller = try await window(store, at: volume.url(newer))
            defer { controller.close() }
            #expect(controller.folder?.inode == second)

            #expect(Darwin.rmdir(volume.path + "/" + newer) == 0, "rmdir: errno \(errno)")
            controller.folderMayHaveChangedForTesting()
            // The path still names a folder, the first: the window shows it, with the defaults.
            #expect(await showsTwin(controller, first), "\(shown(controller.folder?.key.path))")
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
            #expect(try storedMarks(in: database) == ownerUnknown)
            let left = try volume.identity(older)
            #expect(left.inode == first)
            #expect(store.overrides(for: left).isEmpty)
            #expect(store.overrides(for: try volume.identity(older + "/sub")).isEmpty)
        }
    }

    /// Sticks' `twinsgone.sh rm`: the second of two folders listed alike made about a second
    /// before the window opens on the first (which every spelling reaches after the stick is
    /// put back). A choice is made in the first, which is then deleted while its window shows
    /// it. The second, which the name reaches now, is refused the first one's row. Taken for a
    /// folder made again since the window last saw the first there (birth times 2 s early were
    /// allowed for), it was given the choice. Putting the stick back takes more than 3 s here,
    /// so the second's birth time is set 3 s ahead when it is made. The row marked for the
    /// first gets the mark "owner unknown" (B15i): a folder made there later can have its inode.
    @Test(arguments: ["MX_EXFAT_IMAGE"])
    func firstOfTwoListedAlikeDeletedWhileShownLeavesItsChoiceToNeitherOnARealVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            let (first, second) = try await makeTwins(on: volume, in: store)
            let born = Date(timeIntervalSinceNow: 3)
            try FileManager.default.setAttributes([.creationDate: born], ofItemAtPath: volume.path + "/" + newer)
            var info = stat()
            try #require(lstat(volume.path + "/" + newer, &info) == 0 && UInt64(info.st_ino) == second)
            try #require(abs(Double(info.st_birthtimespec.tv_sec) - born.timeIntervalSince1970) < 2, "the birth time was not set")
            try await volume.reattach()
            let controller = try await window(store, at: volume.url(older))
            defer { controller.close() }
            print("informational: the window opened \(Date().timeIntervalSince(born)) s after the second's birth time")
            try #require(controller.folder?.inode == first, "the first folder is not reached")
            controller.userChanged { $0.textSize = 18 }
            #expect(try storedMarks(in: database) == [StoredMark(twinKey, first), StoredMark(twinKey + "/sub", nil)])

            try FileManager.default.removeItem(atPath: volume.path + "/" + older)
            controller.folderMayHaveChangedForTesting()
            #expect(await showsTwin(controller, second), "\(shown(controller.folder?.key.path))")
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
            #expect(try storedMarks(in: database) == [StoredMark(twinKey, UInt64.max), StoredMark(twinKey + "/sub", UInt64.max)])
            #expect(store.overrides(for: try volume.identity(newer)).isEmpty)
        }
    }

    // MARK: Section 6 of the addendum (B15f, B15h, B15i)

    /// Rule B15f, measured with the Release build (re-sticks F1, `legacytwin.sh rename` and
    /// `delete`). The first of two folders listed alike has rows without a mark that a build
    /// from before the listed spelling stored under `realpath`'s composed spelling, not at the
    /// key. The second is made in a later session. In the next one a window shows the first,
    /// which another process renames or deletes. The rows stay under their spelling, owner
    /// unknown: the second, listed alone at the key now, is not given them through A7's
    /// spellings (`legacyRow`), nor is the first at its new place. In the next session too.
    @Test(arguments: ["MX_EXFAT_IMAGE"], ["rename", "delete"])
    func legacyRowsOfTwoListedAlikeGoToNeitherOnARealVolume(image variable: String, how: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            let (first, second) = try await makeTwins(on: volume, in: store, under: older)
            volume.makeFolders(newer + "/sub")
            try await volume.reattach()
            let controller = try await window(store, at: volume.url(older))
            try #require(controller.folder?.inode == first, "the first folder is not reached")
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)

            if how == "rename" { volume.rename(older, "t/y") } else { try volume.remove(older) }
            controller.folderMayHaveChangedForTesting()
            #expect(await showsTwin(controller, second), "\(shown(controller.folder?.key.path))")
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
            let legacy = [StoredMark(older, UInt64.max), StoredMark(older + "/sub", UInt64.max)]
            #expect(try storedMarks(in: database) == legacy)
            var shownBy: [String] = [newer, newer + "/sub"]
            if how == "rename" { shownBy += ["t/y", "t/y/sub"] }
            for relative in shownBy {
                let given = store.overrides(for: try volume.identity(relative))
                #expect(given.isEmpty, "\(shown(relative)): \(given)")
            }
            controller.close()

            try await volume.reattach()
            let relaunched = try FolderSettingsStore(databaseURL: database)
            defer { relaunched.close() }
            for relative in shownBy + [older, older + "/sub"] {
                let given = relaunched.overrides(for: try volume.identity(relative))
                #expect(given.isEmpty, "next session, \(shown(relative)): \(given)")
            }
            #expect(try storedMarks(in: database) == legacy)
        }
    }

    /// Rule B15h, measured with the Release build (re-sticks F2, `rotate.sh exfat new base shown
    /// held`, and FAT32). Two folders never listed alike: Photos, with rows without a mark (an
    /// older build's), and "Photos new". A window shows Photos while another process replaces
    /// it the usual way (`mv Photos "Photos old"; mv "Photos new" Photos`), and the window reads
    /// the notes after both renames, more than a second after its last look. "Photos new" was
    /// there at that look under its own name: no pair is broken, and the rows go with Photos to
    /// "Photos old", in this session and the next. Taken for a pair, they stayed, owner unknown.
    @Test(arguments: ["MX_EXFAT_IMAGE", "MX_FAT_IMAGE"])
    func rotationWithTheNotesReadLateKeepsEveryChoiceOnARealVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("r", "r/Photos", "r/Photos/2024", "r/Photos new", "r/Photos new/2024")
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            store.update(try before5("r/Photos", on: volume)) { $0.sortKey = .size }
            store.update(try before5("r/Photos/2024", on: volume)) { $0.textSize = 13 }
            store.discardCache()
            try await volume.reattach()
            let photos = try volume.inode("r/Photos")
            let year = try volume.inode("r/Photos/2024")
            let controller = try await window(store, at: volume.url("r/Photos"))
            #expect(controller.fileArea.settings.sortKey == .size)
            try await Task.sleep(for: .seconds(1.5))

            volume.rename("r/Photos", "r/Photos old")
            volume.rename("r/Photos new", "r/Photos")
            controller.folderMayHaveChangedForTesting()
            await waitUntilIdle(controller)
            // The row the window read is marked for the folder it showed; the other is still
            // without a mark.
            let moved = [StoredMark("r/Photos old", photos), StoredMark("r/Photos old/2024", nil)]
            let stored = try storedMarks(in: database)
            #expect(stored == moved)
            @MainActor func check(_ store: FolderSettingsStore) throws {
                #expect(store.overrides(for: try volume.identity("r/Photos old")).sortKey == .size)
                #expect(store.overrides(for: try volume.identity("r/Photos old/2024")).textSize == 13)
                #expect(store.overrides(for: try volume.identity("r/Photos")).isEmpty)
                #expect(store.overrides(for: try volume.identity("r/Photos/2024")).isEmpty)
            }
            try check(store)
            controller.close()

            try await volume.reattach()
            let relaunched = try FolderSettingsStore(databaseURL: database)
            defer { relaunched.close() }
            try check(relaunched)
            // Read where it stands now, the row without a mark is marked for its folder.
            let read = [StoredMark("r/Photos old", photos), StoredMark("r/Photos old/2024", year)]
            let storedNext = try storedMarks(in: database)
            #expect(storedNext == read)
        }
    }

    /// Rule B15i, measured with the Release build (re-sticks F3, `fb15.sh fat32 first-deleted`).
    /// Two folders listed alike on FAT, made at once ("\u{3AC}x" and "\u{1F71}x", both listed
    /// decomposed; the decomposed spelling reaches the first). Choices made in the first and in
    /// its subfolder are marked for them. In a later session a window shows the first, which
    /// another process deletes. In the next one a folder is made under the first one's name:
    /// FAT may give it the first one's cluster, so its inode. It is refused the first one's
    /// choices, and so is a subfolder made in it.
    @Test(arguments: ["MX_FAT_IMAGE"])
    func folderMadeAfterOneOfTwoWasDeletedIsRefusedItsChoicesOnARealVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("t", older, older + "/sub", newer, newer + "/sub")
            let first = try volume.inode(older)
            let sub = try volume.inode(older + "/sub")
            try #require(first != (try volume.inode(newer)), "FAT took the two names for one folder")
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            try await volume.reattach()
            let chooser = try await window(store, at: volume.url(older))
            try #require(chooser.folder?.inode == first, "the decomposed spelling does not reach the first folder")
            chooser.userChanged { $0.textSize = 12 }
            #expect(chooser.navigate(to: volume.url(older + "/sub")))
            #expect(await settled(chooser))
            // Not 13, the default the subfolder shows: a pick that changes nothing saves nothing.
            chooser.userChanged { $0.textSize = 14 }
            chooser.close()
            #expect(try storedMarks(in: database) == [StoredMark(twinKey, first), StoredMark(twinKey + "/sub", sub)])

            try await volume.reattach()
            let controller = try await window(store, at: volume.url(older))
            try #require(controller.folder?.inode == first, "the first folder is not reached")
            #expect(controller.fileArea.settings.textSize == 12)
            try FileManager.default.removeItem(atPath: volume.path + "/" + twinKey)
            controller.folderMayHaveChangedForTesting()
            await waitUntilIdle(controller)
            #expect(try storedMarks(in: database) == [StoredMark(twinKey, UInt64.max), StoredMark(twinKey + "/sub", UInt64.max)])
            controller.close()

            try await volume.reattach()
            try #require(Darwin.mkdir(volume.path + "/" + older, 0o755) == 0, "mkdir: errno \(errno)")
            volume.makeFolders(older + "/sub")
            let again = try volume.inode(older)
            print("informational: the folder made again has inode \(again) (the first had \(first)), its subfolder \(try volume.inode(older + "/sub")) (\(sub))")
            let relaunched = try FolderSettingsStore(databaseURL: database)
            defer { relaunched.close() }
            #expect(relaunched.overrides(for: try volume.identity(older)).isEmpty)
            #expect(relaunched.overrides(for: try volume.identity(older + "/sub")).isEmpty)
            let row = FolderIdentity(
                key: FolderKey(volume: try volume.identity("").key.volume, path: twinKey), url: volume.url(older), inode: first,
                volumeRootPath: try volume.identity("").volumeRootPath, supportsPersistentIDs: false, keyedByListing: true)
            #expect(relaunched.overrides(for: row).isEmpty, "a folder with the first one's inode")
        }
    }

    /// Rule B16's condition: a new empty folder, opened and sorted by size; another process puts
    /// a file in it; a text size is chosen at once in the same window (with a second window
    /// opened on it in between, or not). After a relaunch both choices are there. The inode the
    /// folder has before and after its first item is printed: macOS gives a folder it makes on
    /// exFAT a cluster at once [measured: fix2, `mxspike-b16empty.sh`].
    @Test(arguments: ["MX_EXFAT_IMAGE"], [false, true])
    func newFolderGivenItsFirstItemKeepsEveryChoiceOnARealVolume(image variable: String, secondWindow: Bool) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("t", "t/E")
            let made = try volume.inode("t/E")
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            let controller = try await window(store, at: volume.url("t/E"))
            defer { controller.close() }
            controller.userChanged { $0.sortKey = .size }

            #expect(touchedByAnotherProcess(volume.path + "/t/E/first"))
            let given = try volume.inode("t/E")
            print("informational: inode \(made) (real: \(FolderIdentity.isRealInode(made))) -> \(given) after the first item")
            var other: BrowserWindowController?
            if secondWindow {
                let second = try await window(store, at: volume.url("t/E"))
                #expect(second.fileArea.settings.sortKey == .size)
                other = second
            }
            defer { other?.close() }
            controller.userChanged { $0.textSize = 15 }
            await waitUntilIdle(controller)
            #expect(controller.fileArea.settings.sortKey == .size)
            #expect(controller.fileArea.settings.textSize == 15)

            let relaunched = try FolderSettingsStore(databaseURL: database)
            defer { relaunched.close() }
            let own = relaunched.overrides(for: try volume.identity("t/E"))
            #expect(own.sortKey == .size)
            #expect(own.textSize == 15)
        }
    }

    // MARK: Section 7 of the addendum (B15m, B15n, the time step)

    /// Rule B15m, measured with the Release build (re3-sticks F1, `lt2.sh s delete sub`: 6 of 6
    /// gave the rows away; rename and trash were right). Two folders listed alike, with
    /// subfolders, and rows without a mark at their keys (an older build's). In the session
    /// after the second was made every spelling reaches the first: another process looks the
    /// first one's subfolder up (composed) and puts a file in each, a window shows it, and 3 s
    /// later another process deletes the first (`rm -rf`), or it is renamed, or moved to a
    /// Trash. The window reacts by itself, and shows the folder at its path now: the second's
    /// subfolder. The rows stay, owner unknown: the second and its subfolder are given none,
    /// nor is the first at its new place. In the next session too.
    /// Before, the window held the folders above the second's subfolder before the first one's
    /// note was read, let go of the first, and never told it.
    @Test(arguments: ["MX_EXFAT_IMAGE"], ["delete", "rename", "trash"])
    func oneOfTwoListedAlikeLeavingWhileItsSubfolderIsShownLeavesTheRowsToNeitherOnARealVolume(
        image variable: String, how: String
    ) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            let (first, second) = try await makeTwins(on: volume, in: store)
            volume.makeFolders(newer + "/sub", "t/.Trash")
            try await volume.reattach()
            #expect(touchedByAnotherProcess(volume.path + "/" + older + "/f"))
            #expect(touchedByAnotherProcess(volume.path + "/" + older + "/sub/f"))
            #expect(lookedUpByAnotherProcess(volume.path + "/" + older + "/sub"))
            let controller = try await window(store, at: volume.url(older + "/sub"))
            defer { controller.close() }
            let shownSub = try #require(controller.folder?.inode)
            try #require(controller.heldForTesting.above.first?.inode == first, "the first folder is not reached")
            #expect(controller.heldForTesting.above.first?.look?.listedAlike == true)
            #expect(controller.fileArea.settings.sortKey != .size)
            try await Task.sleep(for: .seconds(3))

            let moved = how == "trash" ? "t/.Trash/z" : "t/y"
            if how == "delete" {
                #expect(removedByAnotherProcess(volume.path + "/" + older))
                #expect(volume.listedFolders(in: "t").filter { $0 == bytes("\u{3B1}\u{301}x") }.count == 1, "not deleted")
            } else {
                volume.rename(older, moved)
            }
            let reacted = await eventually(within: 10) {
                controller.folder.map { $0.inode != shownSub } == true && !controller.isBusy && controller.isWatchingFolder
            }
            #expect(reacted, "\(shown(controller.folder?.key.path)) inode \(String(describing: controller.folder?.inode))")
            await waitUntilIdle(controller)
            print("informational (\(how)): the window shows \(shown(controller.folder?.key.path)), inode \(String(describing: controller.folder?.inode)) (the second \(second))")
            #expect(try storedMarks(in: database) == ownerUnknown)
            #expect(controller.fileArea.settings.sortKey != .size)
            var others = [twinKey, twinKey + "/sub"]
            if how != "delete" { others += [moved, moved + "/sub"] }
            @MainActor func check(_ store: FolderSettingsStore, _ session: String) throws {
                for relative in others {
                    let given = store.overrides(for: try volume.identity(relative))
                    #expect(given.isEmpty, "\(session), \(shown(relative)): \(given)")
                }
            }
            try check(store, "this session")
            controller.close()

            try await volume.reattach()
            let relaunched = try FolderSettingsStore(databaseURL: database)
            defer { relaunched.close() }
            try check(relaunched, "next session")
            #expect(try storedMarks(in: database) == ownerUnknown)
        }
    }

    /// Rule B15n, measured with the Release build (re3-sticks F3, `rot2.sh exfat new base sub 3
    /// mkdir oneproc`: 9 of 9 lost on exFAT; lost on FAT too). Photos, with rows without a mark
    /// (an older build's), and a window on Photos/2024. After the window's look "Photos new/2024"
    /// is made, and 3 s later Photos is replaced by it the usual way (`mv Photos "Photos old";
    /// mv "Photos new" Photos`). "Photos new" came under the name by a rename: no twin, though
    /// born after the look. Every choice goes with Photos to "Photos old", in this session and
    /// the next. Taken for a twin made while Photos was shown, the rows stayed, owner unknown.
    @Test(arguments: ["MX_EXFAT_IMAGE", "MX_FAT_IMAGE"])
    func folderReplacedByANewerCopyKeepsEveryChoiceOnARealVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("r", "r/Photos", "r/Photos/2024")
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            store.update(try before5("r/Photos", on: volume)) { $0.sortKey = .size }
            store.update(try before5("r/Photos/2024", on: volume)) { $0.textSize = 13 }
            store.discardCache()
            try await volume.reattach()
            let year = try volume.inode("r/Photos/2024")
            let controller = try await window(store, at: volume.url("r/Photos/2024"))
            #expect(controller.fileArea.settings.textSize == 13)
            try await Task.sleep(for: .seconds(0.5))
            volume.makeFolders("r/Photos new", "r/Photos new/2024")
            try await Task.sleep(for: .seconds(3))

            volume.rename("r/Photos", "r/Photos old")
            volume.rename("r/Photos new", "r/Photos")
            controller.folderMayHaveChangedForTesting()
            await waitUntilIdle(controller)
            // As on other volumes, the window shows the folder at its folder's old path now: the
            // copy's, with the defaults. The row the window read is marked for the folder it
            // showed; the other is still without a mark.
            #expect(await shows(controller, key: "r/Photos/2024"))
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
            #expect(try storedMarks(in: database) == [StoredMark("r/Photos old", nil), StoredMark("r/Photos old/2024", year)])
            @MainActor func check(_ store: FolderSettingsStore) throws {
                #expect(store.overrides(for: try volume.identity("r/Photos old")).sortKey == .size)
                #expect(store.overrides(for: try volume.identity("r/Photos old/2024")).textSize == 13)
                #expect(store.overrides(for: try volume.identity("r/Photos")).isEmpty)
                #expect(store.overrides(for: try volume.identity("r/Photos/2024")).isEmpty)
            }
            try check(store)
            controller.close()

            try await volume.reattach()
            let relaunched = try FolderSettingsStore(databaseURL: database)
            defer { relaunched.close() }
            try check(relaunched)
        }
    }

    /// Rule B15n, measured with the Release build (re3-sticks F4, `youngswap.sh fat two`: 2 of
    /// 7 kept in 4 of 6 runs on FAT16). P and Q, with rows without a mark (an older build's),
    /// made just after an even second; windows on P/a and Q/x look at once, and 3.5 s later P
    /// and Q are swapped through a temporary name, the notes read after the three renames.
    /// FAT cuts birth times to 2 s: each folder seemed born after the windows' look, and was
    /// taken for a twin made while the other was shown. Each was there at the look under its
    /// own name: every choice goes with its folder, in this session and the next.
    @Test(arguments: RealVolumeTests.all)
    func youngSwapKeepsEveryChoiceOnARealVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("t")
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            store.update(try before5("t/P", on: volume)) { $0.sortKey = .size }
            store.update(try before5("t/P/a", on: volume)) { $0.textSize = 11 }
            store.update(try before5("t/Q", on: volume)) { $0.sortKey = .kind }
            store.update(try before5("t/Q/x", on: volume)) { $0.textSize = 14 }
            store.discardCache()
            // Just after an even second: FAT keeps the second before.
            let now = Date().timeIntervalSince1970
            var even = now.rounded(.down) + 1
            if Int(even) % 2 == 1 { even += 1 }
            try await Task.sleep(for: .seconds(even - now + 0.02))
            volume.makeFolders("t/P", "t/P/a", "t/Q", "t/Q/x")
            let first = try await window(store, at: volume.url("t/P/a"))
            defer { first.close() }
            let second = try await window(store, at: volume.url("t/Q/x"))
            defer { second.close() }
            #expect(first.fileArea.settings.textSize == 11)
            #expect(second.fileArea.settings.textSize == 14)
            try await Task.sleep(for: .seconds(3.5))

            volume.rename("t/P", "t/tmp")
            volume.rename("t/Q", "t/P")
            volume.rename("t/tmp", "t/Q")
            first.folderMayHaveChangedForTesting()
            await waitUntilIdle(first)
            await waitUntilIdle(second)
            // P holds the first Q now, and Q the first P.
            @MainActor func check(_ store: FolderSettingsStore, _ session: String) throws {
                #expect(store.overrides(for: try volume.identity("t/P")).sortKey == .kind, "\(session)")
                #expect(store.overrides(for: try volume.identity("t/P/x")).textSize == 14, "\(session)")
                #expect(store.overrides(for: try volume.identity("t/Q")).sortKey == .size, "\(session)")
                #expect(store.overrides(for: try volume.identity("t/Q/a")).textSize == 11, "\(session)")
            }
            try check(store, "this session")
            let stored = try storedMarks(in: database)
            #expect(!stored.contains { $0.madeFor == UInt64.max }, "\(stored)")
            first.close()
            second.close()

            try await volume.reattach()
            let relaunched = try FolderSettingsStore(databaseURL: database)
            defer { relaunched.close() }
            try check(relaunched, "next session")
        }
    }

    /// Rule B15n on FAT, as measured (fix4, `mxspike-b15n.py fat32` and `fat16`: made in 200
    /// of 200 tries for every way of looking, a window showing the first too). There a second
    /// folder listed alike can be made after the first was looked up, but the listed name opens
    /// the first only, and nothing once the first is gone: the second keeps the bytes given as
    /// its key, never the first's, so it is never given the first one's rows. In this session,
    /// after the first is deleted, and in the next session.
    @Test(arguments: RealVolumeTests.fat)
    func folderListedAlikeMadeAfterALookOnFATKeepsItsOwnKeyOnARealVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("t", older)
            let first = try volume.inode(older)
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            defer { store.close() }
            let controller = try await window(store, at: volume.url(older))
            try #require(controller.folder?.inode == first, "the decomposed spelling does not reach the first folder")
            #expect(sameBytes(controller.folder?.key.path, twinKey))
            controller.userChanged { $0.textSize = 12 }
            try await Task.sleep(for: .seconds(0.5))

            try #require(Darwin.mkdir(volume.path + "/" + newer, 0o755) == 0, "FAT refused the second: errno \(errno)")
            let made = try volume.inode(newer)
            try #require(made != first)
            #expect(volume.listedFolders(in: "t").filter { $0 == bytes("\u{3B1}\u{301}x") }.count == 2)
            let mount = volume.path
            func key(_ relative: String) -> String { FolderSpelling.keyPath(ofRelative: relative, belowMount: mount) }
            #expect(sameBytes(key(older), twinKey), "\(shown(key(older)))")
            #expect(sameBytes(key(newer), newer), "\(shown(key(newer)))")

            #expect(Darwin.rmdir(volume.path + "/" + older) == 0, "rmdir: errno \(errno)")
            controller.folderMayHaveChangedForTesting()
            await waitUntilIdle(controller)
            controller.close()
            FolderSpelling.forgetAll()
            #expect(sameBytes(key(newer), newer), "after the first is deleted: \(shown(key(newer)))")
            #expect(try volume.inode(newer) == made)
            try await volume.reattach()
            #expect(sameBytes(key(newer), newer), "next session: \(shown(key(newer)))")
            print("informational: rows \(try storedMarks(in: database))")
        }
    }

    /// B15h without a look, on a real FAT volume, whose birth times are cut to 2 s: a folder
    /// born up to 1.98 s before the clock read when it was made. Stored one second before the
    /// window last saw the folder that left, the other entry may have been made after: made
    /// since, not broken. Stored 3 s before: there then. Adapted from check3's
    /// `birthWithinTwoSecondsOfTheLookOnFATIsNotTakenForBornBeforeIt` (m14, the fine step on
    /// FAT too, passed every test before).
    @Test(arguments: RealVolumeTests.fat)
    func birthWithinTwoSecondsOfTheLastSightOnFATIsTakenForMadeSince(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("t", "t/X")
            let x = try volume.inode("t/X")
            var info = stat()
            try #require(lstat(volume.path + "/t/X", &info) == 0)
            let born = Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000
            let mount = volume.path
            func left(seen: Double) -> Bool {
                FolderSpelling.isNameLeftToAnother(relative: "t/X", belowMount: mount, leftBy: x + 1, seenThereAt: seen, toldAt: nil)
            }
            #expect(!left(seen: born + 1), "stored 1 s before it was last seen there: may have been made after")
            #expect(left(seen: born + 3), "stored 3 s before: there then")
            #expect(FolderSpelling.birthTimeStepForTesting(of: volume.path) == 2)
        }
    }

    // MARK: Rules A8 and F6

    /// Rule A8: a volume keyed by path that is neither FAT nor exFAT keeps `realpath`'s
    /// spelling, with no mark and no listing. UDF here: no persistent IDs, file system "udf".
    /// The test makes its own image, attached `-nobrowse` in `MX_VOLUME_DIR`. Before this test
    /// no test failed when every volume without persistent IDs was taken as listed [verify F2,
    /// mutation m22; the test is verify's `udfFolderIsNotListed`].
    @Test func udfFolderIsNotListed() throws {
        let directory = try #require(ProcessInfo.processInfo.environment["MX_VOLUME_DIR"])
        let base = URL(fileURLWithPath: directory).appendingPathComponent("udf-\(UUID().uuidString)")
        let mountPoint = base.appendingPathComponent("vol")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let image = base.appendingPathComponent("udf.dmg").path
        try #require(hdiutil(["create", "-quiet", "-size", "20m", "-fs", "UDF", "-volname", "MXVUDF", image]) == 0)
        try #require(hdiutil(["attach", "-nobrowse", "-noautoopen", "-mountpoint", mountPoint.path, image]) == 0)
        defer { _ = hdiutil(["detach", mountPoint.path, "-force"]) }
        let root = try #require(FolderIdentity.canonicalPath(of: mountPoint))
        try #require(mkdir(root + "/Photos", 0o755) == 0)
        let folder = try #require(FolderIdentity.resolve(URL(fileURLWithPath: root + "/Photos", isDirectory: true)))
        let type = try? folder.url.resourceValues(forKeys: [.volumeTypeNameKey]).volumeTypeName
        #expect(type == "udf", "\(type ?? "-")")
        #expect(folder.volumeRootPath == root)
        #expect(!folder.supportsPersistentIDs)
        #expect(!folder.keyedByListing)
        #expect(folder.madeFor == nil)
        #expect(folder.foundPath == nil)
        #expect(folder.key.path == "Photos")
        #expect(!folder.isListedAlike)
    }

    /// A first name below the mount point that starts with a combining mark or a joiner: the
    /// folder is below its volume's root, keyed on that volume by its listed name, and marked.
    /// Compared by Characters, the mark joined the slash before it: the folder was keyed
    /// "path:/" with its whole path, off the listed rules [review F6].
    @Test(arguments: RealVolumeTests.all)
    func firstNameStartingWithAMarkOrAJoinerIsKeyedOnItsVolume(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let root = try volume.identity("")
            for name in ["\u{301}x", "\u{200D}y"] {
                volume.makeFolders(name, name + "/sub")
                for relative in [name, name + "/sub"] {
                    let folder = try volume.identity(relative)
                    let inode = try volume.inode(relative)
                    #expect(folder.key.volume == root.key.volume, "\(shown(relative)): \(folder.key.volume)")
                    #expect(folder.volumeRootPath == root.volumeRootPath)
                    #expect(folder.keyedByListing, "\(shown(relative))")
                    #expect(folder.madeFor == Int64(inode), "\(shown(relative))")
                    // Its first name as the mount point's listing gives it.
                    let first = folder.key.path.utf8.split(separator: UInt8(ascii: "/")).first.map { Array($0) } ?? []
                    #expect(volume.listedFolders(in: "").contains(first), "\(shown(folder.key.path))")
                }
            }
        }
    }
}

import Foundation

/// Whether background work may open a folder: `.enter`, or `.skip` with the protected root
/// the folder is in.
nonisolated enum PrivacyDecision: Sendable, Equatable {
    case enter
    case skip(ProtectedLocations.Root)
}

/// Decides, before anything is opened, whether background work (Apply to Subfolders' scan,
/// and later folder sizes) may go into a folder, so it never makes macOS ask the user for
/// access they did not ask for.
///
/// Listing a parent that holds a protected folder asks nothing; the first read inside it does.
/// So a protected place is entered only when the user is already inside it (the folder being
/// viewed is in it), or opened it in this session. `~/Library` and `/private/var/folders` are
/// treated the same way (guarded): not protected themselves, but they hold every kind of app
/// data and Full Disk Access folder.
nonisolated struct PrivacyPolicy: Sendable {
    let locations: ProtectedLocations
    /// Canonical path of the folder the user is viewing (its listing succeeded).
    let context: String
    /// Prompting and guarded roots this process listed successfully in this session.
    let grantedRoots: Set<String>

    func decision(forFolder path: String) -> PrivacyDecision {
        guard let root = locations.root(containing: path) else { return .enter }
        // The user is inside it: whatever is there was reachable without a new prompt.
        if FolderPath.isAtOrInside(FolderPath.normalised(context), root.path) { return .enter }
        if root.kind == .prompting || root.kind == .guarded, grantedRoots.contains(root.path) { return .enter }
        return .skip(root)
    }

    /// Whether any of `folders` may be entered now: a total that left one of them out (a
    /// skipped root the user has opened since, D15) is out of date.
    func entersAny(_ folders: [String]) -> Bool {
        folders.contains { decision(forFolder: $0) == .enter }
    }
}

/// The protected places the user opened in this session. Kept in memory only: a grant from an
/// earlier session proves nothing now (the user may have revoked it), and persisting it would
/// keep names from inside protected places in a file.
@MainActor final class PrivacyGrants {
    static let shared = PrivacyGrants(locations: .current)

    let locations: ProtectedLocations
    private(set) var grantedRoots: Set<String> = []
    /// Told after a root is granted or forgotten, so what was decided with the old set (the
    /// size rows shown) is decided again.
    private var changeHandlers: [@MainActor () -> Void] = []

    init(locations: ProtectedLocations) {
        self.locations = locations
    }

    /// `handler` runs after every change of `grantedRoots`, for the life of this object.
    func onChange(_ handler: @escaping @MainActor () -> Void) {
        changeHandlers.append(handler)
    }

    /// Called after each listing of a window's folder. Only an exact prompting or guarded root
    /// counts: a folder inside one proves nothing (it may be readable through an Open panel or
    /// a drag). A success records the root; a permission error forgets it.
    func recordListing(of path: String, error: (any Error)?) {
        guard let root = locations.root(containing: path), root.kind == .prompting || root.kind == .guarded,
            FolderPath.normalised(path).lowercased() == root.path.lowercased()
        else { return }
        let changed: Bool
        if error == nil {
            changed = grantedRoots.insert(root.path).inserted
        } else if Self.isPermissionError(error) {
            changed = grantedRoots.remove(root.path) != nil
        } else {
            changed = false
        }
        if changed {
            for handler in changeHandlers { handler() }
        }
    }

    /// The granted roots of `kind` only (Apply enters prompting roots the user opened, but never
    /// a guarded one from outside it).
    func grantedRoots(ofKind kind: ProtectedLocations.Kind) -> Set<String> {
        grantedRoots.filter { locations.root(containing: $0)?.kind == kind }
    }

    private static func isPermissionError(_ error: (any Error)?) -> Bool {
        guard let error = error as NSError? else { return false }
        if error.domain == NSPOSIXErrorDomain { return error.code == Int(EPERM) || error.code == Int(EACCES) }
        if error.domain == NSCocoaErrorDomain {
            if error.code == NSFileReadNoPermissionError { return true }
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                return isPermissionError(underlying)
            }
        }
        return false
    }
}

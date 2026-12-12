import Foundation

nonisolated enum PrivacyDecision: Sendable, Equatable {
    case enter
    case skip(ProtectedLocations.Root)
}

/// Decides before opening any folder whether background work may enter it without causing
/// unsolicited macOS TCC privacy prompts.
nonisolated struct PrivacyPolicy: Sendable {
    let locations: ProtectedLocations
    /// Canonical path of the folder currently viewed by the user (normalised & lowercased).
    let context: String
    /// Lowercased normalised keys of prompting/guarded roots listed in this session.
    let grantedRoots: Set<String>

    init(locations: ProtectedLocations, context: String, grantedRoots: Set<String>) {
        self.locations = locations
        self.context = FolderPath.normalised(context)
        self.grantedRoots = Set(grantedRoots.map { FolderPath.normalised($0).lowercased() })
    }

    func decision(forFolder path: String) -> PrivacyDecision {
        guard let root = locations.root(containing: path) else { return .enter }
        let key = root.matchKey
        // The user is already browsing inside this protected root.
        if FolderPath.isAtOrInsideCaseInsensitive(context, root.path) { return .enter }
        // Prompting roots (Desktop, Documents, Downloads, CloudStorage/*) and guarded roots
        // may be entered only after the user explicitly opened them in this session.
        // App-data and FDA (.silent) roots are NEVER entered unless the user is already inside them.
        if (root.kind == .prompting || root.kind == .guarded), grantedRoots.contains(key) { return .enter }
        return .skip(root)
    }

    func entersAny(_ folders: [String]) -> Bool {
        folders.contains { decision(forFolder: $0) == .enter }
    }
}

/// Session-only memory of protected roots the user explicitly opened.
@MainActor final class PrivacyGrants {
    static let shared = PrivacyGrants(locations: .current)

    let locations: ProtectedLocations
    /// Lowercased normalised root paths granted in this session.
    private(set) var grantedRoots: Set<String> = []
    private var nextHandlerID = 0
    private var changeHandlers: [Int: @MainActor () -> Void] = [:]

    init(locations: ProtectedLocations) {
        self.locations = locations
    }

    /// Registers a handler called when `grantedRoots` changes; returns a token to unregister.
    @discardableResult
    func onChange(_ handler: @escaping @MainActor () -> Void) -> Int {
        nextHandlerID += 1
        let id = nextHandlerID
        changeHandlers[id] = handler
        return id
    }

    func removeHandler(_ id: Int) {
        changeHandlers.removeValue(forKey: id)
    }

    func recordListing(of path: String, error: (any Error)?) {
        guard let root = locations.root(containing: path),
            root.kind == .prompting || root.kind == .guarded,
            FolderPath.normalised(path).lowercased() == root.matchKey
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
            for handler in changeHandlers.values { handler() }
        }
    }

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

import AppKit
import Darwin
import Foundation
import Testing

@testable import MacExplorer

private extension SizeState {
    var size: FolderSize? {
        if case .ready(let size, _) = self { return size }
        return nil
    }
}

@Suite("Size service")
@MainActor
struct SizeServiceTests {
    let scratch: Scratch
    let root: String

    init() throws {
        scratch = try Scratch()
        root = try #require(FolderIdentity.canonicalPath(of: scratch.root))
    }

    private func makeRequest(
        _ relative: String, context: String = "", isNetwork: Bool = false
    ) throws -> SizeRequest {
        let contextURL = context.isEmpty ? URL(fileURLWithPath: root, isDirectory: true) : URL(fileURLWithPath: root + "/" + context, isDirectory: true)
        let ctx = try #require(FolderIdentity.resolve(contextURL))
        let url = URL(fileURLWithPath: root + "/" + relative, isDirectory: true)
        let values = try? url.resourceValues(forKeys: Set(FileEntry.resourceKeys))
        let entry = FileEntry(url: url, values: values)
        return SizeRequest(entry: entry, context: ctx, isNetwork: isNetwork)
    }

    private func waitUntilReady(_ obs: SizeObservation) async -> Bool {
        await eventually(within: 5) {
            if case .ready(_, false) = obs.state { return true }
            return false
        }
    }

    @Test func twoObserversShareWalkAndReceiveSize() async throws {
        try scratch.makeFolder("ctx/a")
        try scratch.makeFile("ctx/a/file.bin", bytes: 4096)

        let service = FolderSizeService(locations: ProtectedLocations(home: root + "/home"), grants: PrivacyGrants(locations: ProtectedLocations(home: root + "/home")))
        let req = try makeRequest("ctx/a", context: "ctx")
        var states1: [SizeState] = []
        var states2: [SizeState] = []
        let obs1 = service.observe(req, priority: .visible) { states1.append($0) }
        let obs2 = service.observe(req, priority: .nearby) { states2.append($0) }
        defer {
            obs1.cancelNow()
            obs2.cancelNow()
        }

        #expect(await waitUntilReady(obs1))
        #expect(obs1.state.size?.logical == 4096)
        #expect(obs2.state == obs1.state)
        #expect(states1.last?.size?.logical == 4096)
        #expect(states2.last?.size?.logical == 4096)
    }

    /// Regression test: replacing a folder at the same path with a different folder (new fileID)
    /// must invalidate the cached total instead of showing the old folder's size as current.
    @Test func replacementFolderInvalidatesCachedSizeByFileID() async throws {
        try scratch.makeFolder("ctx/target")
        try scratch.makeFile("ctx/target/big.bin", bytes: 10_000)

        let locations = ProtectedLocations(home: root + "/home")
        let service = FolderSizeService(locations: locations, grants: PrivacyGrants(locations: locations))
        let req1 = try makeRequest("ctx/target", context: "ctx")
        let obs1 = service.observe(req1, priority: .visible) { _ in }
        #expect(await waitUntilReady(obs1))
        #expect(obs1.state.size?.logical == 10_000)
        obs1.cancelNow()

        // Replace folder at identical path with a much smaller new folder (distinct inode).
        try FileManager.default.removeItem(at: scratch.url("ctx/target"))
        try scratch.makeFolder("ctx/target")
        try scratch.makeFile("ctx/target/small.bin", bytes: 42)

        let req2 = try makeRequest("ctx/target", context: "ctx")
        #expect(req1.fileID != req2.fileID)
        let obs2 = service.observe(req2, priority: .visible) { _ in }
        defer { obs2.cancelNow() }
        // Must NOT immediately return stale 10_000 as current.
        #expect(obs2.state.size?.logical != 10_000)
        #expect(await waitUntilReady(obs2))
        #expect(obs2.state.size?.logical == 42)
    }

    @Test func invalidateSubtreeRefreshesObservedFolderAndAncestors() async throws {
        try scratch.makeFolder("ctx/parent/child")
        try scratch.makeFile("ctx/parent/child/a.bin", bytes: 100)

        let locations = ProtectedLocations(home: root + "/home")
        let service = FolderSizeService(locations: locations, grants: PrivacyGrants(locations: locations))
        let obs = service.observe(try makeRequest("ctx/parent", context: "ctx"), priority: .visible) { _ in }
        defer { obs.cancelNow() }
        #expect(await waitUntilReady(obs))
        #expect(obs.state.size?.logical == 100)

        try scratch.makeFile("ctx/parent/child/b.bin", bytes: 250)
        service.invalidateSubtree(at: scratch.url("ctx/parent/child").path)
        #expect(await eventually(within: 5) { obs.state == .ready(FolderSize(logical: 350, files: 2, folders: 1), stale: false) })
    }

    @Test func privacyGrantsReevaluateProtectedRows() async throws {
        for folder in [
            "home/Desktop/a", "home/Documents/b", "home/Library/Containers/c/d",
            "home/Library/Application Support/app", "home/Library/Mail/x", "home/Library/Fonts/fdir", "home/dev/e",
        ] {
            try scratch.makeFolder(folder)
            try scratch.makeFile(folder + "/f", bytes: 10)
        }

        let homePath = root + "/home"
        let locations = ProtectedLocations(home: homePath)
        let grants = PrivacyGrants(locations: locations)
        let trace = WalkTrace()
        let service = FolderSizeService(locations: locations, grants: grants)
        service.trace = trace

        let homeObs = service.observe(try makeRequest("home"), priority: .visible) { _ in }
        let libObs = service.observe(try makeRequest("home/Library", context: "home"), priority: .visible) { _ in }
        defer {
            homeObs.cancelNow()
            libObs.cancelNow()
        }

        #expect(await waitUntilReady(homeObs))
        #expect(homeObs.state.size?.logical == 10)
        guard case .unavailable(.notGranted(let libRoot)) = libObs.state else {
            Issue.record("Expected Library unavailable before grant, got \(libObs.state)")
            return
        }
        #expect(libRoot.kind == .guarded)
        #expect(trace.paths(under: homePath + "/Library").isEmpty)

        // Grant ~/Library listing: Fonts is walked, while Containers, Application Support, and Mail are skipped.
        grants.recordListing(of: homePath + "/Library", error: nil)
        #expect(await waitUntilReady(libObs))
        #expect(libObs.state.size?.logical == 10)
        #expect(trace.paths(under: homePath + "/Library/Containers").isEmpty)
        #expect(trace.paths(under: homePath + "/Library/Application Support").isEmpty)
        #expect(trace.paths(under: homePath + "/Library/Mail").isEmpty)
        #expect(!trace.paths(under: homePath + "/Library/Fonts").isEmpty)
    }

    @Test func sizeCellContentFormattingInEnglishAndFrench() {
        let locations = ProtectedLocations(home: "/Users/alice")
        let en = Locale(identifier: "en_US")
        let fr = Locale(identifier: "fr_FR")

        var one = Exclusions()
        one.unreadableFolders = 1
        #expect(SizeCellContent.leftOut(one, locations: locations, locale: en) == "1 folder couldn’t be read.")
        #expect(SizeCellContent.leftOut(one, locations: locations, locale: fr) == "1 dossier n’a pas pu être lu.")
        #expect(SizeCellContent.leftOut(Exclusions(), locations: locations, locale: en) == nil)

        let size = FolderSize(logical: 2048, files: 3, exclusions: one)
        let cell = SizeCellContent.content(for: .ready(size, stale: true), locations: locations, locale: en)
        #expect(cell == CellContent(FileSizeText.string(2048), toolTip: "1 folder couldn’t be read."))
    }
}

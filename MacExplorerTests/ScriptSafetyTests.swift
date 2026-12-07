import AppKit
import Foundation
import Testing
import os

@testable import MacExplorer

/// A scripted run never lists the real home folder: `open` and `newwindow` refuse a path that
/// does not resolve to a folder, and a window that cannot show its folder falls back to the fake
/// home given with `-MXProtectedHome`, or lists nothing without one. Runs that are not scripted
/// keep the real home folder (WP2 safety fixes).
///
/// Nothing here lists the real home: the script runs against the test host's app delegate,
/// which has no settings store, so even a script that did not refuse the path could open no
/// window; and the windows below are given the scripted fallback explicitly.
@Suite("Scripted runs never list the real home", .serialized)
@MainActor
struct ScriptSafetyTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func waitUntilIdle(_ controller: BrowserWindowController) async throws {
        let deadline = Date().addingTimeInterval(10)
        try await Task.sleep(for: .milliseconds(20))
        while controller.isBusy, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// `-MXScript "open /nonexistent/x; state; quit"`, run command by command (quit aside):
    /// `open` says the folder does not exist and makes no window, so `state` has none to show.
    @Test func openingAMissingFolderMakesNoWindow() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate)
        let runner = ScriptRunner(script: "open /nonexistent/x; state; newwindow /nonexistent/x; state; quit", app: app)
        #expect(runner.commands.last == "quit")
        ScriptRunner.transcript.withLock { $0 = [] }
        defer { ScriptRunner.transcript.withLock { $0 = nil } }
        for command in runner.commands.dropLast() { await runner.run(command) }
        let lines = ScriptRunner.transcript.withLock { $0 } ?? []
        #expect(
            lines == [
                "> open /nonexistent/x", "open: no such folder /nonexistent/x", "> state", "no window",
                "> newwindow /nonexistent/x", "newwindow: no such folder /nonexistent/x", "> state", "no window",
            ], "\(lines)")
        #expect(app.windowControllers.isEmpty)
    }

    /// The paths `open` and `newwindow` accept: absolute, and resolving to a folder (through a
    /// symbolic link too). A missing path, a relative one and a file are refused.
    @Test func scriptsShowOnlyFoldersThatResolve() throws {
        let folder = try scratch.makeFolder("A")
        try scratch.makeFile("A/file.txt", bytes: 1)
        try FileManager.default.createSymbolicLink(at: scratch.url("link"), withDestinationURL: folder)
        #expect(ScriptRunner.folderToShow(folder.path, "open") != nil)
        #expect(ScriptRunner.folderToShow(scratch.url("link").path, "open") != nil)
        #expect(ScriptRunner.folderToShow("/nonexistent/x", "open") == nil)
        #expect(ScriptRunner.folderToShow(folder.path + "/missing", "open") == nil)
        #expect(ScriptRunner.folderToShow(folder.path + "/file.txt", "open") == nil)
        #expect(ScriptRunner.folderToShow("A", "open") == nil)
        #expect(ScriptRunner.folderToShow("", "open") == nil)
    }

    /// The home folder of a run: the real one when not scripted, whatever `-MXProtectedHome`
    /// says; when scripted, the fake one, or none without it.
    @Test func aScriptedRunsHomeIsItsFakeHomeOrNone() throws {
        let fake = try scratch.makeFolder("home")
        #expect(AppEnvironment.browsingHome(isScripted: true, protectedHomeOverride: nil) == nil)
        let scripted = try #require(AppEnvironment.browsingHome(isScripted: true, protectedHomeOverride: fake.path))
        #expect(FolderIdentity.fileSystemPath(scripted) == FolderIdentity.canonicalPath(of: fake))
        #expect(scripted.hasDirectoryPath)
        let real = FileManager.default.homeDirectoryForCurrentUser
        #expect(AppEnvironment.browsingHome(isScripted: false, protectedHomeOverride: nil) == real)
        #expect(AppEnvironment.browsingHome(isScripted: false, protectedHomeOverride: fake.path) == real)
        // This test process is not scripted: its windows keep the real home as their fallback.
        #expect(!AppEnvironment.isScripted)
        #expect(AppDelegate.homeURL == real)
    }

    /// A window asked to open on a folder that does not resolve, or on none (`send newWindow:`),
    /// with a scripted run's fallback: nothing listed without a fake home, the fake home with one.
    @Test func aWindowThatCannotShowItsFolderFallsBackToTheFakeHomeOrNothing() async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        let missing = URL(fileURLWithPath: "/nonexistent/x", isDirectory: true)

        for folder in [missing, nil] {
            let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
            controller.open(
                folder: folder, selecting: [], cascadingFrom: nil,
                fallback: AppEnvironment.browsingHome(isScripted: true, protectedHomeOverride: nil))
            try await waitUntilIdle(controller)
            #expect(controller.folder == nil)
            #expect(controller.fileArea.displayedNodes.isEmpty)
            #expect(controller.scriptState().hasPrefix("folder=- "), "\(controller.scriptState())")
            controller.close()
        }

        let fake = try scratch.makeFolder("home")
        try scratch.makeFile("home/fake-home-marker", bytes: 1)
        let fakeHome = try scratch.identity("home")
        for folder in [missing, nil] {
            let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
            controller.open(
                folder: folder, selecting: [], cascadingFrom: nil,
                fallback: AppEnvironment.browsingHome(isScripted: true, protectedHomeOverride: fake.path))
            try await waitUntilIdle(controller)
            #expect(controller.folder?.path == fakeHome.path)
            #expect(controller.fileArea.displayedNodes.map(\.name) == ["fake-home-marker"])
            controller.close()
        }
        // Showing folders stores nothing.
        #expect(store.storedFolderCount == 0)
    }
}

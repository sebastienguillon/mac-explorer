import Foundation
import Testing

@testable import MacExplorer

/// A throwaway folder tree in the temporary directory, removed when the test ends.
final class Scratch {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacExplorerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    var databaseURL: URL { root.appendingPathComponent("settings.sqlite") }

    func url(_ relative: String) -> URL {
        root.appendingPathComponent(relative, isDirectory: true)
    }

    @discardableResult
    func makeFolder(_ relative: String) throws -> URL {
        let url = url(relative)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    func makeFile(_ relative: String, bytes: Int) throws -> URL {
        let target = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: target)
        return target
    }

    func identity(_ relative: String) throws -> FolderIdentity {
        try #require(FolderIdentity.resolve(url(relative)))
    }

    func move(_ from: String, to: String) throws {
        try FileManager.default.moveItem(at: url(from), to: url(to))
    }

    /// The scratch folder and every folder in it, as made a minute ago (their birth time), as
    /// folders made before a test began are.
    func backdateFolders() throws {
        let earlier = Date(timeIntervalSinceNow: -60)
        var folders = [root]
        if let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) {
            for case let item as URL in items where (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                folders.append(item)
            }
        }
        for folder in folders {
            try FileManager.default.setAttributes([.creationDate: earlier], ofItemAtPath: folder.path)
        }
    }
}

@MainActor
func eventually(within seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

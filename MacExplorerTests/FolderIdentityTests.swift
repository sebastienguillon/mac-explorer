import Foundation
import Testing

@testable import MacExplorer

@Suite("Folder identity and path normalisation")
@MainActor
struct FolderIdentityPathTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    @Test func resolveReturnsCanonicalInodeAndPersistentIDsOnBootVolume() throws {
        let dir = try scratch.makeFolder("Alpha/Beta")
        let identity = try #require(FolderIdentity.resolve(dir))
        #expect(identity.supportsPersistentIDs)
        #expect(identity.inode > 0)
        #expect(identity.key.volume == "boot")
        #expect(identity.path.hasSuffix("/Alpha/Beta"))
    }

    @Test func locatedNowFollowsRenameOnPersistentVolume() throws {
        let a = try scratch.makeFolder("OldName")
        let idBefore = try #require(FolderIdentity.resolve(a))
        try scratch.move("OldName", to: "NewName")
        let followed = try #require(idBefore.locatedNow())
        #expect(followed.inode == idBefore.inode)
        #expect(followed.path.hasSuffix("/NewName"))
    }

    @Test func normalisedHandlesFirmlinkRootsWithoutCollapsingDataVolume() {
        #expect(FolderPath.normalised("/System/Volumes/Data") == "/System/Volumes/Data")
        #expect(FolderPath.normalised("/System/Volumes/Data/") == "/System/Volumes/Data")
        #expect(FolderPath.normalised("/System/Volumes/Data/Users/alice") == "/Users/alice")
        #expect(FolderPath.normalised("/System/Volumes/Data/Applications/Foo.app") == "/Applications/Foo.app")
        #expect(FolderPath.normalised("/System/Volumes/Data/CustomNonFirmlink") == "/System/Volumes/Data/CustomNonFirmlink")
        #expect(FolderPath.normalised("/") == "/")
        #expect(FolderPath.normalised("/Users/alice/") == "/Users/alice")
    }

    @Test func caseInsensitiveContainmentCheck() {
        #expect(FolderPath.isAtOrInsideCaseInsensitive("/Users/Seb/Documents/Sub", "/users/seb/documents"))
        #expect(FolderPath.isAtOrInsideCaseInsensitive("/Users/Seb/Documents", "/users/seb/documents"))
        #expect(!FolderPath.isAtOrInsideCaseInsensitive("/Users/Seb/DocumentsExtra", "/users/seb/documents"))
    }
}

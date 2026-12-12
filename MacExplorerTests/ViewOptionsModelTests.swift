import Foundation
import Testing

@testable import MacExplorer

/// The step-2 settings model: every list option is a folder's own choice, stored sparsely and
/// read leniently, resolved option by option over the defaults layers.
@Suite("View options model")
struct ViewOptionsModelTests {
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]  // as the store writes
        return encoder
    }()

    private func decode(_ json: String) throws -> FolderViewOverrides {
        try JSONDecoder().decode(FolderViewOverrides.self, from: Data(json.utf8))
    }

    private func encode(_ overrides: FolderViewOverrides) throws -> String {
        String(decoding: try encoder.encode(overrides), as: UTF8.self)
    }

    // MARK: Codec

    @Test func everyFieldRoundTrips() throws {
        var overrides = FolderViewOverrides()
        overrides.layout = .thumbnails
        overrides.sortKey = .dateAdded
        overrides.sortAscending = false
        overrides.thumbnailSize = 256
        overrides.windowWidth = 900
        overrides.windowHeight = 600.5
        overrides.columns = [
            "dateAdded": ColumnOverride(visible: true),
            "kind": ColumnOverride(visible: false, width: 140),
            "tags": ColumnOverride(visible: true),  // a column a later version adds
        ]
        overrides.columnOrder = ["name", "kind", "dateModified", "tags", "size"]
        overrides.textSize = 15
        overrides.iconSize = 32
        overrides.useRelativeDates = false
        overrides.showIconPreview = false
        overrides.calculateAllSizes = true
        overrides.unknown = [
            "futureOption": .array([.number(1), .string("x"), .null, .object(["a": .bool(true)])])
        ]

        let json = try encode(overrides)
        let decoded = try decode(json)
        #expect(decoded == overrides)
        #expect(try encode(decoded) == json)
        // Every field is set, so every key must be in the JSON and read back above.
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        for key in FolderViewOverrides.CodingKeys.allCases {
            #expect(object[key.rawValue] != nil, "\(key.rawValue) is not written")
        }
        #expect(object["futureOption"] != nil)
    }

    @Test(arguments: [
        #"{"layout":"thumbnails"}"#,
        #"{"sortAscending":false,"sortKey":"size","thumbnailSize":256}"#,
        #"{"layout":"list","sortAscending":true,"sortKey":"kind","thumbnailSize":96,"windowHeight":740,"windowWidth":1200}"#,
        // §3.3 of the design: a folder with list options.
        #"{"calculateAllSizes":true,"columnOrder":["name","kind","dateModified","dateCreated","size","version","comments","dateLastOpened","dateAdded"],"columns":{"dateAdded":{"visible":true},"kind":{"width":140}},"iconSize":32,"layout":"list","sortAscending":false,"sortKey":"dateAdded","textSize":15,"useRelativeDates":false}"#,
    ])
    func storedRecordsReencodeByteForByte(json: String) throws {
        #expect(try encode(try decode(json)) == json)
    }

    @Test func unreadableColumnFieldsAreSkippedOneByOne() throws {
        let overrides = try decode(
            #"{"columns":{"kind":{"width":"wide"},"size":{"visible":false},"comments":{"visible":"yes","width":250},"version":3},"textSize":14}"#
        )
        #expect(overrides.columns["size"] == ColumnOverride(visible: false))
        // Kind had nothing readable left.
        #expect(overrides.columns["kind"] == nil)
        #expect(overrides.columns["comments"] == ColumnOverride(width: 250))
        #expect(overrides.columns["version"] == nil)
        #expect(overrides.textSize == 14)
        #expect(try encode(overrides) == #"{"columns":{"comments":{"width":250},"size":{"visible":false}},"textSize":14}"#)
    }

    @Test func directionIsReadOnlyWithItsColumn() throws {
        let alone = try decode(#"{"sortAscending":false}"#)
        #expect(alone.sortKey == nil)
        #expect(alone.sortAscending == nil)
        #expect(alone.isEmpty)

        let unknownColumn = try decode(#"{"layout":"list","sortAscending":false,"sortKey":"tags"}"#)
        #expect(unknownColumn.sortKey == nil)
        #expect(unknownColumn.sortAscending == nil)
        #expect(unknownColumn.layout == .list)
    }

    @Test func emptyColumnEntriesAreNotChoices() {
        var overrides = FolderViewOverrides()
        overrides.columns["kind"] = ColumnOverride()
        #expect(overrides.isEmpty)
        overrides.setColumn(.kind, visible: false)
        overrides.columns["kind"]?.visible = nil
        #expect(overrides == FolderViewOverrides())
    }

    @Test func recordedWidthsAreWholePoints() {
        var overrides = FolderViewOverrides()
        overrides.setColumn(.size, width: 120.6)
        overrides.setColumn(.size, visible: false)
        #expect(overrides.columns["size"] == ColumnOverride(visible: false, width: 121))
    }

    // MARK: Resolution

    @Test func columnOrderIsNormalised() {
        #expect(ListColumn.normalisedOrder([]) == ListColumn.builtInOrder)
        #expect(ListColumn.normalisedOrder(ListColumn.builtInOrder.map(\.rawValue)) == ListColumn.builtInOrder)
        // Unknown and repeated ids dropped, Name first, each missing column after the column
        // it follows in the built-in order.
        let order = ListColumn.normalisedOrder(["kind", "tags", "size", "kind", "name", "dateModified"])
        #expect(
            order == [.name, .kind, .version, .comments, .dateLastOpened, .dateAdded, .size, .dateModified, .dateCreated])

        var own = FolderViewOverrides()
        own.columnOrder = ["size", "tags", "name", "dateModified"]
        let settings = FolderViewSettings(own)
        #expect(
            settings.columns.map(\.column) == [
                .name, .size, .kind, .version, .comments, .dateLastOpened, .dateAdded, .dateModified, .dateCreated,
            ])
        // The stored order is never rewritten.
        #expect(own.columnOrder == ["size", "tags", "name", "dateModified"])
    }

    @Test func builtInValuesAreFindersFactoryValues() {
        let settings = FolderViewSettings.defaults
        #expect(settings.layout == .list)
        #expect(settings.sortKey == .name && settings.sortAscending)
        #expect(settings.thumbnailSize == 128)
        #expect(settings.textSize == 13 && settings.iconSize == 16)
        #expect(settings.useRelativeDates && settings.showIconPreview && !settings.calculateAllSizes)
        #expect(settings.columns.map(\.column) == ListColumn.builtInOrder)
        #expect(settings.columns.filter(\.isVisible).map(\.column) == [.name, .dateModified, .size, .kind])
        #expect(settings.columns.map(\.width) == [nil, 181, 181, 97, 115, 75, 300, 187, 181])
    }

    @Test func layersResolvePerOption() {
        var own = FolderViewOverrides()
        own.setColumn(.kind, visible: false)
        own.textSize = 11
        var app = ViewDefaults()
        app.list.setColumn(.dateAdded, visible: true)
        app.list.setColumn(.kind, visible: true)
        app.list.setColumn(.kind, width: 200)
        app.list.textSize = 15
        app.list.calculateAllSizes = true
        var finder = ViewDefaults()
        finder.list.calculateAllSizes = false
        finder.list.useRelativeDates = false
        finder.list.setColumn(.size, width: 120)

        let settings = FolderViewSettings(own: own, defaults: [app, finder])
        #expect(settings.column(.dateAdded)?.isVisible == true)
        #expect(settings.column(.kind)?.isVisible == false)
        #expect(settings.column(.kind)?.width == 200)  // hiding Kind said nothing about its width
        #expect(settings.column(.size)?.width == 120)
        #expect(settings.textSize == 11)
        #expect(settings.calculateAllSizes)  // the app's defaults come before Finder's
        #expect(!settings.useRelativeDates)
        #expect(settings.showIconPreview)
    }

    @Test func sortKeyAndDirectionComeFromOneLayer() {
        var defaults = ViewDefaults()
        defaults.list.sortKey = .kind
        defaults.list.sortAscending = false

        var own = FolderViewOverrides()
        own.sortKey = .size
        let bySize = FolderViewSettings(own: own, defaults: [defaults])
        #expect(bySize.sortKey == .size)
        #expect(bySize.sortAscending == false)

        // The folder's own key never takes the defaults' direction, even for the same key.
        own.sortKey = .kind
        #expect(FolderViewSettings(own: own, defaults: [defaults]).sortAscending == true)

        // A direction without a key is no sort.
        var directionOnly = FolderViewOverrides()
        directionOnly.sortAscending = true
        let fallback = FolderViewSettings(own: directionOnly, defaults: [defaults])
        #expect(fallback.sortKey == .kind)
        #expect(fallback.sortAscending == false)
    }

    @Test func eachLayoutHasItsOwnDefaultSort() {
        var app = ViewDefaults()
        app.list.sortKey = .size
        app.list.sortAscending = false
        app.thumbnails.sortKey = .dateCreated

        var list = FolderViewOverrides()
        list.layout = .list
        var thumbnails = FolderViewOverrides()
        thumbnails.layout = .thumbnails
        let inList = FolderViewSettings(own: list, defaults: [app])
        let inThumbnails = FolderViewSettings(own: thumbnails, defaults: [app])
        #expect(inList.sortKey == .size && !inList.sortAscending)
        #expect(inThumbnails.sortKey == .dateCreated && !inThumbnails.sortAscending)
        // No layout chosen: list.
        #expect(FolderViewSettings(own: FolderViewOverrides(), defaults: [app]).sortKey == .size)

        // A folder's own sort wins in both layouts.
        for var own in [list, thumbnails] {
            own.sortKey = .kind
            own.sortAscending = true
            let settings = FolderViewSettings(own: own, defaults: [app])
            #expect(settings.sortKey == .kind && settings.sortAscending)
        }
    }

    @Test func thumbnailSizeComesFromTheThumbnailsLayer() {
        var app = ViewDefaults()
        app.list.thumbnailSize = 64  // not a list option: ignored
        app.thumbnails.thumbnailSize = 256
        #expect(FolderViewSettings(own: FolderViewOverrides(), defaults: [app]).thumbnailSize == 256)
        var own = FolderViewOverrides()
        own.thumbnailSize = 96
        #expect(FolderViewSettings(own: own, defaults: [app]).thumbnailSize == 96)
    }

    @Test func defaultsNeverGiveALayout() {
        var app = ViewDefaults()
        app.list.layout = .thumbnails
        app.thumbnails.layout = .thumbnails
        #expect(FolderViewSettings(own: FolderViewOverrides(), defaults: [app]).layout == .list)
    }

    @Test func nameWidthOnlyFromAFolder() throws {
        var own = FolderViewOverrides()
        own.setColumn(.name, width: 300)
        own.setColumn(.size, width: 150)
        let settings = FolderViewSettings(own)
        #expect(settings.column(.name)?.width == 300)

        let record = settings.asDefaults(.list, over: FolderViewOverrides())
        #expect(record.columns["name"] == nil)
        #expect(record.columns["size"] == ColumnOverride(visible: true, width: 150))

        let finder = FinderViewDefaults.parse(try FinderFixture.standardViewSettings())
        #expect(finder.list.columns["name"] == nil)

        // Even a defaults record holding one does not size Name: it fills the window.
        var app = ViewDefaults()
        app.list.setColumn(.name, width: 400)
        #expect(FolderViewSettings(own: FolderViewOverrides(), defaults: [app, finder]).column(.name)?.width == nil)
        let store = try FolderSettingsStore(databaseURL: nil, finderDefaults: finder)
        store.setAppDefaults(record, for: .list)
        #expect(store.defaultSettings(for: .list).column(.name)?.width == nil)
    }

    @Test func textAndIconSizesAreClamped() {
        func resolved(_ change: (inout FolderViewOverrides) -> Void) -> FolderViewSettings {
            var own = FolderViewOverrides()
            change(&own)
            return FolderViewSettings(own)
        }
        #expect(resolved { $0.textSize = 9 }.textSize == 10)
        #expect(resolved { $0.textSize = 30 }.textSize == 16)
        #expect(resolved { $0.textSize = 12 }.textSize == 12)
        #expect(resolved { $0.iconSize = 20 }.iconSize == 16)
        #expect(resolved { $0.iconSize = 28 }.iconSize == 32)
        #expect(resolved { $0.iconSize = 64 }.iconSize == 32)
        #expect(resolved { $0.thumbnailSize = 1000 }.thumbnailSize == 512)
        #expect(resolved { $0.setColumn(.size, width: 10) }.column(.size)?.width == 40)
        #expect(resolved { $0.setColumn(.comments, width: 9000) }.column(.comments)?.width == 7680)
        #expect(resolved { $0.setColumn(.name, width: 20) }.column(.name)?.width == 80)
    }

    // MARK: Defaults actions (pure parts)

    @Test func restoringListKeepsLayoutAndWindowSize() throws {
        let overrides = try decode(
            #"{"calculateAllSizes":true,"columnOrder":["name","kind"],"columns":{"kind":{"visible":false}},"futureOption":1,"iconSize":32,"layout":"thumbnails","showIconPreview":false,"sortAscending":false,"sortKey":"size","textSize":15,"thumbnailSize":200,"useRelativeDates":false,"windowHeight":700,"windowWidth":1000}"#
        )
        let list = overrides.restoring(.list)
        #expect(try encode(list) == #"{"futureOption":1,"layout":"thumbnails","thumbnailSize":200,"windowHeight":700,"windowWidth":1000}"#)
        #expect(overrides.hasChoices(in: .list))
        #expect(!list.hasChoices(in: .list))
        #expect(list.hasChoices(in: .thumbnails))

        let thumbnails = overrides.restoring(.thumbnails)
        #expect(thumbnails.sortKey == nil && thumbnails.thumbnailSize == nil)
        #expect(thumbnails.layout == .thumbnails && thumbnails.windowWidth == 1000 && thumbnails.textSize == 15)
        #expect(thumbnails.columns == overrides.columns)

        // Window size and layout alone are no choice of either panel.
        var sizeOnly = FolderViewOverrides()
        sizeOnly.layout = .list
        sizeOnly.windowWidth = 800
        #expect(!sizeOnly.hasChoices(in: .list) && !sizeOnly.hasChoices(in: .thumbnails))
    }

    @Test(arguments: ViewOptionsScope.allCases)
    func restoreThenReplaceScopeRoundTrips(scope: ViewOptionsScope) throws {
        let overrides = try decode(
            #"{"calculateAllSizes":true,"columnOrder":["name","kind"],"columns":{"kind":{"visible":false}},"iconSize":32,"layout":"thumbnails","sortAscending":false,"sortKey":"size","textSize":15,"thumbnailSize":200,"windowWidth":1000}"#
        )
        #expect(overrides.restoring(scope).replacingScope(scope, from: overrides) == overrides)
        #expect(overrides.keeping(scope).layout == nil && overrides.keeping(scope).windowWidth == nil)

        // A choice made after the Restore, outside its scope, survives its undo.
        var later = overrides.restoring(scope)
        later.layout = .list
        later.windowHeight = 640
        let undone = later.replacingScope(scope, from: overrides)
        #expect(undone.layout == .list && undone.windowHeight == 640)
        #expect(undone.keeping(scope) == overrides.keeping(scope))
    }

    @Test func useAsDefaultsWritesEffectiveValuesOfItsScopeOnly() {
        var own = FolderViewOverrides()
        own.layout = .thumbnails
        own.windowWidth = 900
        own.thumbnailSize = 300
        own.textSize = 15
        var app = ViewDefaults()
        app.list.setColumn(.dateCreated, visible: true)
        app.list.columns["tags"] = ColumnOverride(visible: true)
        app.list.columnOrder = ["name", "tags", "kind", "size"]
        let settings = FolderViewSettings(own: own, defaults: [app])

        let list = settings.asDefaults(.list, over: app.list)
        #expect(list.layout == nil && list.windowWidth == nil && list.thumbnailSize == nil)
        #expect(list.textSize == 15 && list.iconSize == 16 && list.useRelativeDates == true)
        #expect(list.calculateAllSizes == false && list.showIconPreview == true)
        #expect(list.columns["dateCreated"] == ColumnOverride(visible: true, width: 181))
        #expect(list.columns["tags"] == ColumnOverride(visible: true))  // a newer version's column kept
        #expect(list.columnOrder?.first == "name")
        #expect(list.columnOrder?.firstIndex(of: "tags") == 1)
        #expect(list.columnOrder?.filter { ListColumn(rawValue: $0) != nil } == settings.columns.map(\.column.rawValue))
        #expect(list.sortKey == .name && list.sortAscending == true)

        let thumbnails = settings.asDefaults(.thumbnails, over: FolderViewOverrides())
        var expected = FolderViewOverrides()
        expected.sortKey = .name
        expected.sortAscending = true
        expected.thumbnailSize = 300
        #expect(thumbnails == expected)
    }

    @Test func differsComparesOneScopeWithoutNameWidth() {
        var own = FolderViewOverrides()
        own.setColumn(.name, width: 500)
        let a = FolderViewSettings(own)
        #expect(!a.differs(from: .defaults, in: .list))
        own.thumbnailSize = 200
        let b = FolderViewSettings(own)
        #expect(!b.differs(from: .defaults, in: .list))
        #expect(b.differs(from: .defaults, in: .thumbnails))
        own.setColumn(.kind, visible: false)
        #expect(FolderViewSettings(own).differs(from: .defaults, in: .list))
        own = FolderViewOverrides()
        own.sortKey = .kind
        #expect(FolderViewSettings(own).differs(from: .defaults, in: .thumbnails))
    }

    // MARK: Finder's defaults

    @Test func finderParseKeepsKnownColumnsAndHonoursImportsSort() throws {
        let standard = try FinderFixture.standardViewSettings()
        #expect(FinderViewDefaults.importsSort == false)  // off in every package (Q1 answered: Name A→Z)

        let parsed = FinderViewDefaults.parse(standard, importsSort: false)
        let list = parsed.list
        #expect(list.calculateAllSizes == true)
        #expect(list.useRelativeDates == true)
        #expect(list.showIconPreview == true)
        #expect(list.textSize == 13)
        #expect(list.iconSize == 16)
        #expect(Set(list.columns.keys) == Set(ListColumn.builtInOrder.dropFirst().map(\.rawValue)))
        #expect(list.columnOrder == ListColumn.builtInOrder.map(\.rawValue))
        #expect(list.columns["kind"] == ColumnOverride(visible: true, width: 115))
        #expect(list.columns["dateCreated"] == ColumnOverride(visible: false, width: 181))
        #expect(list.sortKey == nil && list.sortAscending == nil)
        #expect(list.layout == nil && list.thumbnailSize == nil && list.windowWidth == nil)
        #expect(parsed.thumbnails == FolderViewOverrides())

        let withSort = FinderViewDefaults.parse(standard, importsSort: true)
        #expect(withSort.list.sortKey == .size)
        #expect(withSort.list.sortAscending == false)
        #expect(withSort.thumbnails.sortKey == nil)  // arrangeBy = none
        #expect(withSort.thumbnails.thumbnailSize == nil)  // the icon view's 512 is not a thumbnail size

        // An icon view arranged by a known key gives the thumbnails' default sort.
        var arranged = standard
        var icons = try #require(standard["IconViewSettings"] as? [String: Any])
        icons["arrangeBy"] = "dateAdded"
        arranged["IconViewSettings"] = icons
        #expect(FinderViewDefaults.parse(arranged, importsSort: true).thumbnails.sortKey == .dateAdded)
        #expect(FinderViewDefaults.parse(arranged, importsSort: false).thumbnails.sortKey == nil)

        // Resolved, Finder's layer shows the built-in columns with sizes calculated.
        let settings = FolderViewSettings(own: FolderViewOverrides(), defaults: [parsed])
        #expect(settings.calculateAllSizes)
        #expect(settings.columns.filter(\.isVisible).map(\.column) == [.name, .dateModified, .size, .kind])
    }

    @Test func finderOlderListRecordIsReadByIndex() throws {
        var standard = try FinderFixture.standardViewSettings()
        standard["ExtendedListViewSettingsV2"] = nil
        let list = FinderViewDefaults.parse(standard, importsSort: true).list
        #expect(list.columnOrder == ["name", "dateModified", "dateCreated", "size", "kind", "version", "comments", "dateLastOpened"])
        #expect(list.columns["label"] == nil && list.columns["name"] == nil)
        #expect(list.columns["size"] == ColumnOverride(visible: true, width: 97))
        #expect(list.sortKey == .size && list.sortAscending == false)
        #expect(list.calculateAllSizes == true)
    }

    @Test func finderBooleansMayBeStrings() {
        let standard: [String: Any] = [
            "ExtendedListViewSettingsV2": [
                "calculateAllSizes": "YES", "useRelativeDates": "0", "showIconPreview": NSNumber(value: 1),
                "textSize": "12", "columns": [["identifier": "dateAdded", "visible": "true", "width": "190"]],
            ] as [String: Any]
        ]
        let list = FinderViewDefaults.parse(standard).list
        #expect(list.calculateAllSizes == true)
        #expect(list.useRelativeDates == false)
        #expect(list.showIconPreview == true)
        #expect(list.textSize == 12)
        #expect(list.columns["dateAdded"] == ColumnOverride(visible: true, width: 190))
        #expect(FinderViewDefaults.parse([:]) == ViewDefaults())
    }
}

/// Paths are strings built and compared one way everywhere.
@Suite("Paths and protected locations")
struct PathTests {
    @Test func folderPathHelpers() {
        #expect(FolderPath.child("/", "Users") == "/Users")
        #expect(FolderPath.child("/a", "b") == "/a/b")
        #expect(FolderPath.child("/Volumes/USB", "DCIM") == "/Volumes/USB/DCIM")

        #expect(FolderPath.normalised("//Users//x///Desktop/") == "/Users/x/Desktop")
        #expect(FolderPath.normalised("/") == "/")
        #expect(FolderPath.normalised("//") == "/")
        #expect(FolderPath.normalised("/System/Volumes/Data/Users/x") == "/Users/x")
        #expect(FolderPath.normalised("/System/Volumes/Data") == "/System/Volumes/Data")
        #expect(FolderPath.normalised("/System/Volumes/DataX/a") == "/System/Volumes/DataX/a")
        #expect(FolderPath.normalised("/private/tmp/é b/") == "/private/tmp/é b")

        #expect(FolderPath.isAtOrInside("/a/b", "/a/b"))
        #expect(FolderPath.isAtOrInside("/a/b/c", "/a/b"))
        #expect(!FolderPath.isAtOrInside("/a/bc", "/a/b"))
        #expect(!FolderPath.isAtOrInside("/a", "/a/b"))
        #expect(FolderPath.isAtOrInside("/Users", "/"))
        #expect(!FolderPath.isAtOrInside("/A/B", "/a/b"))  // byte for byte
    }

    @Test func fileEntryPathIsRootAware() {
        let entry = FileEntry(url: URL(fileURLWithPath: "/").appendingPathComponent("Users"), values: nil)
        #expect(entry.path == "/Users")
        #expect(FolderPath.child("/", entry.name) == entry.path)
    }

    @Test func protectedLocationsClassifyRealHomeStrings() {
        let locations = ProtectedLocations(home: "/Users/x")
        func root(_ path: String) -> ProtectedLocations.Root? { locations.root(containing: path) }

        #expect(root("/Users/x/Documents/a")?.path == "/Users/x/Documents")
        #expect(root("/Users/x/Documents/a")?.kind == .prompting)
        for path in ["/System/Volumes/Data/Users/x/Desktop", "//Users/x/Desktop", "/Users/x/Desktop/", "/users/X/DESKTOP/y"] {
            #expect(root(path)?.path == "/Users/x/Desktop", "\(path)")
            #expect(root(path)?.kind == .prompting)
        }
        #expect(root("/Users/x/Downloads")?.kind == .prompting)
        #expect(root("/Users/x/Library/Mobile Documents/com~apple~CloudDocs/a")?.path == "/Users/x/Library/Mobile Documents")
        #expect(root("/Users/x/Library/CloudStorage")?.kind == .prompting)
        #expect(root("/Users/x/Library/CloudStorage/Dropbox/a/b")?.path == "/Users/x/Library/CloudStorage/Dropbox")
        #expect(root("/Users/x/Library/CloudStorage/Dropbox/a/b")?.kind == .prompting)

        #expect(root("/Users/x/Library/Containers/com.a/Data")?.path == "/Users/x/Library/Containers/com.a")
        #expect(root("/Users/x/Library/Containers/com.a/Data")?.kind == .appData)
        #expect(root("/Users/x/Library/Containers")?.path == "/Users/x/Library/Containers")
        #expect(root("/Users/x/Library/Group Containers/g.b")?.kind == .appData)
        #expect(root("/Users/x/Library/Daemon Containers/u/Data")?.path == "/Users/x/Library/Daemon Containers/u")

        #expect(root("/Users/x/Library/Mail")?.kind == .silent)
        #expect(root("/Users/x/Library/Mail/V10/a")?.path == "/Users/x/Library/Mail")
        #expect(root("/Users/x/Library/Metadata/CoreSpotlight/x")?.kind == .silent)
        #expect(root("/Users/x/Library/Application Support/com.apple.TCC")?.kind == .silent)
        #expect(root("/Users/x/Library/Application Support/AddressBook/a")?.kind == .silent)
        #expect(root("/Library/Application Support/com.apple.TCC/TCC.db")?.kind == .silent)
        #expect(root("/Users/x/.Trash/old")?.kind == .silent)
        #expect(root("/Users/x/Pictures/Photos Library.photoslibrary/x")?.kind == .silent)
        #expect(root("/Users/x/Pictures/Photos Library.photoslibrary/x")?.path == "/Users/x/Pictures/Photos Library.photoslibrary")
        #expect(root("/Volumes/Disk/Old.photoslibrary")?.kind == .silent)

        #expect(root("/Users/x/Library/Caches")?.path == "/Users/x/Library/Caches")
        #expect(root("/Users/x/Library/Caches")?.kind == .appData)
        #expect(root("/Users/x/Library/Fonts")?.path == "/Users/x/Library")
        #expect(root("/Users/x/Library/Fonts")?.kind == .guarded)
        #expect(root("/Users/x/Library")?.kind == .guarded)
        #expect(root("/private/var/folders/ab/cd")?.path == "/private/var/folders")
        #expect(root("/private/var/folders/ab/cd")?.kind == .guarded)

        #expect(root("/Users/x/dev") == nil)
        #expect(root("/Users/x") == nil)
        #expect(root("/Users/xy/Desktop") == nil)
        #expect(root("/Users/x/Desktopper") == nil)
        #expect(root("/Applications") == nil)
        #expect(root("/") == nil)
    }

    @Test func protectedRootsAreNamedAsFinderNamesThem() {
        // A fake home's folders take the names the real home's have, without reading anything.
        let locations = ProtectedLocations(home: "/private/tmp/fake-home")
        #expect(locations.root(containing: "/private/tmp/fake-home/Library/Fonts")?.displayName == String(localized: "Library"))
        #expect(locations.root(containing: "/private/tmp/fake-home/Desktop")?.displayName == String(localized: "Desktop"))
        #expect(locations.root(containing: "/private/tmp/fake-home/Library/Containers/com.a/x")?.displayName == "com.a")
        #expect(locations.root(containing: "/private/tmp/fake-home/Library/Mail")?.displayName == "Mail")
    }
}

/// Sorting by the new columns; values that arrive later are keyed by path.
@Suite("Sorting by the new columns")
struct SorterTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    @Test func sorterNewKeys() async throws {
        // Items moved into the folder one after another: c, a, b (date added).
        try scratch.makeFolder("stage")
        let list = try scratch.makeFolder("list")
        for name in ["a", "b", "c"] { try scratch.makeFile("stage/\(name)", bytes: 1) }
        try scratch.makeFolder("stage/dir")
        for name in ["c", "a", "b", "dir"] {
            try FileManager.default.moveItem(
                atPath: scratch.root.appendingPathComponent("stage/\(name)").path,
                toPath: list.appendingPathComponent(name).path)
            try await Task.sleep(for: .milliseconds(20))
        }
        // Created: b oldest, then c, then a.
        let base = Date(timeIntervalSinceReferenceDate: 700_000_000)
        for (name, offset) in [("b", 0.0), ("c", 100), ("a", 200), ("dir", 300)] {
            try FileManager.default.setAttributes(
                [.creationDate: base.addingTimeInterval(offset)], ofItemAtPath: list.appendingPathComponent(name).path)
        }
        let entries = try await FolderLoader.load(list)
        func names(_ key: SortKey, ascending: Bool, _ values: SortValues = SortValues(), _ only: [FileEntry]? = nil) -> [String] {
            FileSorter.sorted(only ?? entries, by: key, ascending: ascending, values: values).map(\.name)
        }
        #expect(entries.allSatisfy { $0.added != nil && $0.attributeModified != nil && $0.fileID != nil })
        #expect(names(.dateCreated, ascending: true) == ["b", "c", "a", "dir"])
        #expect(names(.dateAdded, ascending: false) == ["dir", "b", "a", "c"])

        func path(_ name: String) -> [UInt8] { SortValues.key(entries.first { $0.name == name }!.path) }
        var values = SortValues()
        values.lastOpened = [path("a"): base, path("c"): base.addingTimeInterval(-50)]
        values.versions = [path("a"): "1.10", path("b"): "1.9", path("dir"): "2"]
        values.comments = [path("c"): "zèbre", path("b"): "abricot"]
        values.folderSizes = [path("dir"): 10]
        // Missing values are smaller than any value.
        #expect(names(.dateLastOpened, ascending: false, values) == ["a", "c", "b", "dir"])
        #expect(names(.dateLastOpened, ascending: true, values) == ["b", "dir", "c", "a"])
        #expect(names(.version, ascending: true, values) == ["c", "b", "a", "dir"])
        #expect(names(.comments, ascending: true, values) == ["a", "dir", "b", "c"])
        // Files have their size; the folder only from `folderSizes`, by its path.
        #expect(names(.size, ascending: false, values) == ["dir", "a", "b", "c"])
        #expect(names(.size, ascending: false) == ["a", "b", "c", "dir"])
        // Keyed by path, not by name: a value for another folder's "dir" does not apply.
        var elsewhere = SortValues()
        elsewhere.folderSizes = [SortValues.key("/elsewhere/dir"): 10]
        #expect(names(.size, ascending: false, elsewhere) == ["a", "b", "c", "dir"])

        let background = await FileSorter.sortedInBackground(entries, by: .version, ascending: false, values: values)
        #expect(background.map(\.name) == ["dir", "a", "b", "c"])
    }
}

/// The model, the column metadata, the paths and the sorter are used off the main actor (the
/// background sorter, the walkers). This only compiles if they are nonisolated.
@Suite("Isolation")
struct IsolationTests {
    private nonisolated struct Results: Sendable {
        var settings: FolderViewSettings
        var order: [ListColumn]
        var child: String
        var sorted: [String]
        var protectedKind: ProtectedLocations.Kind?
        var wasOffMain: Bool
    }

    private nonisolated enum Gate {
        @concurrent
        static func run() async -> Results {
            var own = FolderViewOverrides()
            own.textSize = 15
            own.setColumn(.kind, visible: false)
            let settings = FolderViewSettings(own: own, defaults: [ViewDefaults()])
            let entries = ["b", "a"].map { FileEntry(url: URL(fileURLWithPath: "/nowhere/\($0)"), values: nil) }
            return Results(
                settings: settings,
                order: ListColumn.builtInOrder,
                child: FolderPath.child("/", "Users"),
                sorted: FileSorter.sorted(entries, by: .name, ascending: true, values: SortValues()).map(\.name),
                protectedKind: ProtectedLocations(home: "/Users/x").root(containing: "/Users/x/Desktop")?.kind,
                wasOffMain: pthread_main_np() == 0)
        }
    }

    @Test func isolationGate() async {
        let results = await Gate.run()
        #expect(results.wasOffMain)
        #expect(results.settings.textSize == 15)
        #expect(results.settings.column(.kind)?.isVisible == false)
        #expect(results.order == ListColumn.builtInOrder)
        #expect(results.child == "/Users")
        #expect(results.sorted == ["a", "b"])
        #expect(results.protectedKind == .prompting)
    }
}

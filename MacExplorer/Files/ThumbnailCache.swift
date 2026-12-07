import AppKit
@preconcurrency import QuickLookThumbnailing
import UniformTypeIdentifiers

/// Quick Look thumbnails (the system's own, as Finder uses), cached in memory.
///
/// Requests are rounded up to a few pixel sizes so that resizing thumbnails does not
/// regenerate them for every step of the slider.
final class ThumbnailCache {
    static let shared = ThumbnailCache()

    private let cache = NSCache<NSString, NSImage>()

    init() {
        cache.totalCostLimit = 256 * 1024 * 1024
    }

    static func bucket(for pointSize: CGFloat) -> CGFloat {
        for size: CGFloat in [32, 64, 128, 256, 512, 1024] where pointSize <= size { return size }
        return 1024
    }

    /// `iconMode` asks Quick Look for a thumbnail drawn as a file icon (a frame around pictures,
    /// a page with a turned corner for documents), which is what the list shows in place of
    /// the type icon; the thumbnails layout and the preview pane show the plain picture.
    func cachedThumbnail(for entry: FileEntry, pointSize: CGFloat, scale: CGFloat, iconMode: Bool = false) -> NSImage? {
        cache.object(forKey: key(entry, Self.bucket(for: pointSize), scale, iconMode))
    }

    /// Waiting callers share one Quick Look request per thumbnail. When none waits any more
    /// (items scrolled past, a folder left), the request is cancelled after a short grace
    /// period: a reload cancels its items and asks again for the same thumbnails at once, and
    /// must not throw away the work in progress, or a folder that keeps changing would never
    /// show its thumbnails.
    func thumbnail(for entry: FileEntry, pointSize: CGFloat, scale: CGFloat, iconMode: Bool = false) async -> NSImage? {
        let bucket = Self.bucket(for: pointSize)
        let key = key(entry, bucket, scale, iconMode)
        if let cached = cache.object(forKey: key) { return cached }
        guard !Task.isCancelled else { return nil }
        let pending =
            inFlight[key as String] ?? start(key, url: entry.url, bucket: bucket, scale: scale, iconMode: iconMode)
        pending.waiters += 1
        let request = pending.task
        let name = key as String
        let image = await withTaskCancellationHandler {
            await request?.value
        } onCancel: {
            Task { @MainActor in self.release(pending, key: name) }
        }
        return Task.isCancelled ? nil : image
    }

    /// Requests being made, for tests.
    var requestsInFlight: Int { inFlight.count }

    private final class PendingRequest {
        var task: Task<NSImage?, Never>?
        var waiters = 0
    }

    private var inFlight: [String: PendingRequest] = [:]
    private static let cancellationGrace: Duration = .milliseconds(300)

    private func start(_ key: NSString, url: URL, bucket: CGFloat, scale: CGFloat, iconMode: Bool) -> PendingRequest {
        let pending = PendingRequest()
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: bucket, height: bucket), scale: scale, representationTypes: .all)
        request.iconMode = iconMode
        let generator = QLThumbnailGenerator.shared
        pending.task = Task { [weak self] in
            // The async form ignores task cancellation; only the generator can stop a request.
            let representation = try? await withTaskCancellationHandler {
                try await generator.generateBestRepresentation(for: request)
            } onCancel: {
                generator.cancel(request)
            }
            guard let self else { return nil }
            if self.inFlight[key as String] === pending { self.inFlight[key as String] = nil }
            guard let representation, !Task.isCancelled else { return nil }
            let image = representation.nsImage
            let pixels = image.size.width * image.size.height * scale * scale * 4
            self.cache.setObject(image, forKey: key, cost: Int(pixels))
            return image
        }
        inFlight[key as String] = pending
        return pending
    }

    private func release(_ pending: PendingRequest, key: String) {
        pending.waiters -= 1
        guard pending.waiters <= 0 else { return }
        Task { [weak self] in
            try? await Task.sleep(for: Self.cancellationGrace)
            guard let self, pending.waiters <= 0, self.inFlight[key] === pending else { return }
            self.inFlight[key] = nil
            pending.task?.cancel()
        }
    }

    /// A file's image changes with its contents, so its date is part of the key. A folder's
    /// date changes whenever an item is added or removed, but its image does not: keyed by
    /// date, a folder that keeps changing would be drawn again, and cached again, every time.
    /// An icon-mode thumbnail is a different image of the same file, so it has its own key.
    private func key(_ entry: FileEntry, _ bucket: CGFloat, _ scale: CGFloat, _ iconMode: Bool) -> NSString {
        let stamp = entry.isFolder ? 0 : entry.modified?.timeIntervalSinceReferenceDate ?? 0
        let mode = iconMode ? "|icon" : ""
        return "\(entry.url.path(percentEncoded: false))|\(Int(bucket))|\(Int(scale))|\(stamp)\(mode)" as NSString
    }
}

/// Whether a file's Quick Look thumbnail can stand in for its type icon at a given icon size.
///
/// Apple's thumbnail extensions declare the smallest size at which their thumbnails are worth
/// drawing (`QLThumbnailMinimumDimension`, in points, in the Info.plist of each
/// `/System/Library/ExtensionKit/Extensions/*ThumbnailExtension.appex`): 33 for text and fonts,
/// 17 for web pages, Office documents, contacts, calendars and clippings. `QLThumbnailGenerator`
/// does not apply it: a 16-pt request for a text file still returns a thumbnail of the page,
/// a blank white square at list sizes, the same for every text, source, Markdown or JSON file.
/// So the list applies it, and those files keep their type icon (the Swift bird, the JSON
/// braces), as the extension that draws their thumbnails intends.
nonisolated enum IconPreview {
    /// Quick Look picks the thumbnailer by the type Launch Services gives the file, which the
    /// listing has already read. The extension alone is not enough: LICENSE, README (plain text)
    /// and Makefile (Make source) have none, but are drawn by the text thumbnailer all the same.
    static func isLegible(_ entry: FileEntry, atPointSize pointSize: CGFloat) -> Bool {
        isLegible(entry.url, contentType: entry.contentType, atPointSize: pointSize)
    }

    /// Without a content type (it could not be read), the one the extension names.
    static func isLegible(_ url: URL, contentType: UTType? = nil, atPointSize pointSize: CGFloat) -> Bool {
        guard let type = contentType ?? UTType(filenameExtension: url.pathExtension) else { return true }
        return pointSize >= minimumPointSize(for: type)
    }

    /// The first row a type conforms to wins. The rows go from the extensions that name the most
    /// specific types to the broadest, so a type that two extensions could take goes to the one
    /// that names it: SVG (an image and XML) to the image extension, XHTML (XML) to the web one,
    /// CSV (plain text) to the Office one, each of which lists that type by name.
    static func minimumPointSize(for type: UTType) -> CGFloat {
        minimumPointSizes.first { row in row.types.contains { type.conforms(to: $0) } }?.points ?? 0
    }

    private static let minimumPointSizes: [(types: [UTType], points: CGFloat)] = [
        // ImageThumbnailExtension and AudiovisualThumbnailExtension declare no minimum.
        ([.image, .audiovisualContent], 0),
        (
            identifiers(
                // WebThumbnailExtension
                "public.html", "public.xhtml", "com.apple.webarchive",
                // OfficeThumbnailExtension (every Office Open XML type conforms to openxml)
                "org.openxmlformats.openxml", "com.microsoft.word.doc", "com.microsoft.word.dot",
                "com.microsoft.excel.xls", "com.microsoft.excel.xlt", "com.microsoft.powerpoint.ppt",
                "com.microsoft.powerpoint.pot", "com.microsoft.powerpoint.pps",
                "public.comma-separated-values-text",
                // ContactThumbnailExtension, CalendarThumbnailExtension, ClippingsThumbnailExtension
                "public.vcard", "public.contact", "com.apple.ical.ics", "com.apple.finder.clipping"),
            17
        ),
        (
            identifiers(
                // TextThumbnailExtension (plain text includes every source file and Markdown)
                "public.plain-text", "public.rtf", "com.apple.rtfd", "com.apple.property-list", "public.xml",
                "public.json", "org.oasis-open.opendocument.text",
                // FontThumbnailExtension
                "public.font"),
            33
        ),
    ]

    private static func identifiers(_ identifiers: String...) -> [UTType] {
        identifiers.compactMap { UTType($0) }
    }
}

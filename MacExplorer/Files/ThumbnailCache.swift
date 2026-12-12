import AppKit
@preconcurrency import QuickLookThumbnailing
import UniformTypeIdentifiers

/// Quick Look thumbnails cached in memory, keyed by exact path bytes + fileID + size + mtime
/// so replaced files on FAT/exFAT or NFC/NFD siblings never serve stale images.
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

    func cachedThumbnail(for entry: FileEntry, pointSize: CGFloat, scale: CGFloat, iconMode: Bool = false) -> NSImage? {
        cache.object(forKey: key(entry, Self.bucket(for: pointSize), scale, iconMode))
    }

    func thumbnail(for entry: FileEntry, pointSize: CGFloat, scale: CGFloat, iconMode: Bool = false) async -> NSImage? {
        let bucket = Self.bucket(for: pointSize)
        let nsKey = key(entry, bucket, scale, iconMode)
        if let cached = cache.object(forKey: nsKey) { return cached }
        guard !Task.isCancelled else { return nil }

        let byteKey = Array((nsKey as String).utf8)
        let pending: PendingRequest
        if let existing = inFlight[byteKey] {
            existing.graceTask?.cancel()
            existing.graceTask = nil
            pending = existing
        } else {
            pending = start(nsKey, byteKey: byteKey, url: entry.url, bucket: bucket, scale: scale, iconMode: iconMode)
        }

        let waiterID = pending.addWaiter()
        let image: NSImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                pending.registerContinuation(id: waiterID, continuation)
            }
        } onCancel: {
            Task { @MainActor in
                self.cancelWaiter(id: waiterID, on: pending, byteKey: byteKey)
            }
        }
        return Task.isCancelled ? nil : image
    }

    var requestsInFlight: Int { inFlight.count }

    private final class PendingRequest {
        var task: Task<Void, Never>?
        var graceTask: Task<Void, Never>?
        private var nextWaiterID = 0
        private var continuations: [Int: CheckedContinuation<NSImage?, Never>] = [:]
        var isCompleted = false
        var result: NSImage?

        var waiterCount: Int { continuations.count }

        func addWaiter() -> Int {
            nextWaiterID += 1
            return nextWaiterID
        }

        func registerContinuation(id: Int, _ continuation: CheckedContinuation<NSImage?, Never>) {
            if isCompleted {
                continuation.resume(returning: result)
            } else {
                continuations[id] = continuation
            }
        }

        func cancelWaiter(id: Int) {
            if let continuation = continuations.removeValue(forKey: id) {
                continuation.resume(returning: nil)
            }
        }

        func complete(with image: NSImage?) {
            guard !isCompleted else { return }
            isCompleted = true
            result = image
            let waiting = continuations.values
            continuations.removeAll()
            for continuation in waiting {
                continuation.resume(returning: image)
            }
        }
    }

    private var inFlight: [[UInt8]: PendingRequest] = [:]
    private static let cancellationGrace: Duration = .milliseconds(300)

    private func start(
        _ nsKey: NSString, byteKey: [UInt8], url: URL, bucket: CGFloat, scale: CGFloat, iconMode: Bool
    ) -> PendingRequest {
        let pending = PendingRequest()
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: bucket, height: bucket), scale: scale, representationTypes: .all)
        request.iconMode = iconMode
        let generator = QLThumbnailGenerator.shared

        pending.task = Task { [weak self] in
            let representation = try? await withTaskCancellationHandler {
                try await generator.generateBestRepresentation(for: request)
            } onCancel: {
                generator.cancel(request)
            }
            guard let self else {
                pending.complete(with: nil)
                return
            }
            pending.graceTask?.cancel()
            pending.graceTask = nil
            if self.inFlight[byteKey] === pending { self.inFlight[byteKey] = nil }
            guard let representation, !Task.isCancelled else {
                pending.complete(with: nil)
                return
            }
            let image = representation.nsImage
            let pixels = image.size.width * image.size.height * scale * scale * 4
            self.cache.setObject(image, forKey: nsKey, cost: Int(pixels))
            pending.complete(with: image)
        }
        inFlight[byteKey] = pending
        return pending
    }

    private func cancelWaiter(id: Int, on pending: PendingRequest, byteKey: [UInt8]) {
        pending.cancelWaiter(id: id)
        guard pending.waiterCount == 0, !pending.isCompleted else { return }
        pending.graceTask?.cancel()
        pending.graceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.cancellationGrace)
            guard !Task.isCancelled, let self, pending.waiterCount == 0, self.inFlight[byteKey] === pending else { return }
            self.inFlight[byteKey] = nil
            pending.task?.cancel()
            pending.complete(with: nil)
        }
    }

    /// Includes `fileID` and `size` alongside `modified` so replaced files within the same
    /// timestamp tick (FAT32 2 s) or with preserved mtimes never show stale thumbnails.
    private func key(_ entry: FileEntry, _ bucket: CGFloat, _ scale: CGFloat, _ iconMode: Bool) -> NSString {
        let stamp = entry.isFolder ? 0 : entry.modified?.timeIntervalSinceReferenceDate ?? 0
        let fileID = entry.fileID ?? 0
        let size = entry.isFolder ? 0 : (entry.size ?? 0)
        let mode = iconMode ? "|icon" : ""
        return "\(entry.path)|\(fileID)|\(size)|\(Int(bucket))|\(Int(scale))|\(stamp)\(mode)" as NSString
    }
}

/// Applies Apple's `QLThumbnailMinimumDimension` rules so small list icons keep legible type icons.
nonisolated enum IconPreview {
    static func isLegible(_ entry: FileEntry, atPointSize pointSize: CGFloat) -> Bool {
        isLegible(entry.url, contentType: entry.contentType, atPointSize: pointSize)
    }

    static func isLegible(_ url: URL, contentType: UTType? = nil, atPointSize pointSize: CGFloat) -> Bool {
        guard let type = contentType ?? UTType(filenameExtension: url.pathExtension) else { return true }
        return pointSize >= minimumPointSize(for: type)
    }

    static func minimumPointSize(for type: UTType) -> CGFloat {
        minimumPointSizes.first { row in row.types.contains { type.conforms(to: $0) } }?.points ?? 0
    }

    private static let minimumPointSizes: [(types: [UTType], points: CGFloat)] = [
        ([.image, .audiovisualContent], 0),
        (
            identifiers(
                "public.html", "public.xhtml", "com.apple.webarchive",
                "org.openxmlformats.openxml", "com.microsoft.word.doc", "com.microsoft.word.dot",
                "com.microsoft.excel.xls", "com.microsoft.excel.xlt", "com.microsoft.powerpoint.ppt",
                "com.microsoft.powerpoint.pot", "com.microsoft.powerpoint.pps",
                "public.comma-separated-values-text",
                "public.vcard", "public.contact", "com.apple.ical.ics", "com.apple.finder.clipping"),
            17
        ),
        (
            identifiers(
                "public.plain-text", "public.rtf", "com.apple.rtfd", "com.apple.property-list", "public.xml",
                "public.json", "org.oasis-open.opendocument.text",
                "public.font"),
            33
        ),
    ]

    private static func identifiers(_ identifiers: String...) -> [UTType] {
        identifiers.compactMap { UTType($0) }
    }
}

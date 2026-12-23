import AppKit

/// One paste's progress and its Stop button.
///
/// The sheet only appears when the work takes more than a moment, and steps aside whenever a
/// question or an error needs the window.
@MainActor final class TransferSession {
    let progress = TransferProgress()
    /// Set by Stop: the copy under way is abandoned and cleaned up, finished items stay.
    let cancel = CancelFlag()
    /// Ends the measuring of the sources once the paste is over.
    let stopMeasuring = CancelFlag()

    private let title: String
    private let allowsStop: Bool
    private weak var window: NSWindow?
    private var sheet: ProgressSheet?
    private var pending: Task<Void, Never>?

    init(title: String, window: NSWindow?, allowsStop: Bool = true) {
        self.title = title
        self.window = window
        self.allowsStop = allowsStop
    }

    /// Call before each stretch of work. The sheet comes up if the work is still going after a moment.
    func show() {
        guard sheet == nil, pending == nil, let window, window.isVisible else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            self.present()
        }
    }

    /// Call before asking or telling the user anything.
    func hide() {
        pending?.cancel()
        pending = nil
        sheet?.end()
        sheet = nil
    }

    /// Call when the paste is over, however it ended.
    func finish() {
        hide()
        stopMeasuring.set()
    }

    private func present() {
        guard sheet == nil, let window, window.isVisible else { return }
        let progress = progress
        let sheet = ProgressSheet(title: title, cancel: allowsStop ? cancel : nil, cancelTitle: String(localized: "Stop")) {
            Self.status(progress.snapshot)
        }
        self.sheet = sheet
        window.beginSheet(sheet.window)
    }

    /// "1.2 GB of 4.5 GB" and a filling bar once the total is known, the amount done until then.
    static func status(_ snapshot: TransferProgress.Snapshot) -> ProgressSheet.Status {
        let done = ByteCountFormatter.string(fromByteCount: snapshot.bytesDone, countStyle: .file)
        guard let total = snapshot.totalBytes, total > 0 else {
            return ProgressSheet.Status(text: snapshot.bytesDone > 0 ? done : "", fraction: nil)
        }
        let totalText = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        return ProgressSheet.Status(
            text: String(localized: "\(done) of \(totalText)"),
            fraction: min(1, Double(snapshot.bytesDone) / Double(total)))
    }
}

import DiskArbitration
import Foundation
import Synchronization

/// The volume key of a FAT volume the kernel gave a random UUID.
///
/// A FAT volume's UUID is made from its serial number. While a volume with that serial is
/// mounted, the kernel gives the next one a random UUID (version 4) instead, new at each mount
/// [measured: 120 mounts, 120 values]: keyed by it, what was chosen on that volume was lost at
/// its next mount. DiskArbitration answers the UUID made from the serial for that volume too
/// [measured: one answer for both volumes in 144 of 144 looks], so its answer is the key.
///
/// An answer is remembered by the kernel's UUID alone. A random UUID belongs to one mount and
/// never comes back, so a remembered answer cannot serve another volume. A mount point, a
/// device number and `f_fsid` are given to other volumes in turn [measured]: none of them may
/// key an answer.
///
/// DiskArbitration is asked off the caller's thread, on a queue of this source's own, and waited
/// for `answerWait` at most. `resolve` runs on the main thread: asked there under the lock and
/// with no limit, a busy or hung `diskarbitrationd` (probing a damaged disk) held every window's
/// navigation for as long as it took [review F4]. Not answered in time, the volume is keyed by
/// the kernel's UUID for now and nothing is remembered: that UUID is the mount's own, so the
/// worst is a choice that is not found again at the next mount, never another volume's. The
/// question goes on, the only one for that mount, and its answer is remembered when it comes,
/// for the resolves after it. The lock is never held while a question is out. A question with a
/// session of its own took a median 170 µs about "/" (110 µs with a session kept) [measured:
/// fix2/b, `mxspike-dacost`]; a remembered answer takes 0.1 µs.
nonisolated final class VolumeUUIDSource: Sendable {
    static let shared = VolumeUUIDSource()

    /// DiskArbitration's answer for a FAT volume with no serial: one value for every such
    /// volume [measured], so never a key.
    static let noUUID = "00000000-0000-0000-0000-000000000000"
    /// A session sees a few mounts; a full table is emptied, not searched for what to drop.
    static let capacity = 64
    /// How long a resolve waits for DiskArbitration's answer, from the moment the question was
    /// asked: about 100 ms. A resolve that comes while a question has been out longer waits not
    /// at all.
    static let answerWait = DispatchTimeInterval.milliseconds(100)

    /// One question about one mount: the resolves that want its answer wait for it together.
    private final class Question: Sendable {
        let answered = DispatchGroup()
        let deadline: DispatchTime
        /// The key it gave: nil until it came back, and when DiskArbitration had no answer.
        let key = Mutex<String?>(nil)

        init(deadline: DispatchTime) {
            self.deadline = deadline
        }
    }

    private struct State {
        /// The key to use, by the kernel's UUID.
        var keys: [String: String] = [:]
        /// The questions out, by the kernel's UUID: one for each mount.
        var asking: [String: Question] = [:]
    }

    private enum Lookup {
        case known(String)
        case waiting(Question)
        case asking(Question)
    }

    private let state = Mutex(State())
    /// DiskArbitration, or what a test makes stand for it: the volume UUID of the volume mounted
    /// at a mount point, nil when it gives none.
    private let lookup: @Sendable (_ mountPoint: String) -> String?
    /// Questions are asked here, one after the other. A queue of its own gets a thread at once,
    /// also while the shared ones are busy.
    private let questions = DispatchQueue(label: "VolumeUUIDSource", qos: .userInitiated)

    init() {
        lookup = Self.diskArbitrationUUID
    }

    #if DEBUG
        /// Tests: `lookup` stands for DiskArbitration (nil: it has no answer).
        init(lookup: @escaping @Sendable (_ mountPoint: String) -> String?) {
            self.lookup = lookup
        }
    #endif

    /// The key of the volume mounted at `mountPoint`, which the kernel knows as `uuid`:
    /// DiskArbitration's UUID when it has a real one, else `uuid`.
    ///
    /// All zeros is no UUID: `uuid` stays, and that is remembered. With no answer at all, or no
    /// answer yet after `answerWait`, `uuid` stays too, but nothing is remembered: the next call
    /// asks again, or waits for the question still out.
    func key(forKernelUUID uuid: String, mountPoint: String) -> String {
        let lookup = state.withLock { state -> Lookup in
            if let known = state.keys[uuid] { return .known(known) }
            if let asking = state.asking[uuid] { return .waiting(asking) }
            let question = Question(deadline: .now() + Self.answerWait)
            question.answered.enter()
            state.asking[uuid] = question
            return .asking(question)
        }
        let question: Question
        switch lookup {
        case .known(let key):
            return key
        case .waiting(let asking):
            question = asking
        case .asking(let asking):
            question = asking
            questions.async { self.ask(asking, forKernelUUID: uuid, mountPoint: mountPoint) }
        }
        guard question.answered.wait(timeout: question.deadline) == .success else { return uuid }
        return question.key.withLock { $0 } ?? uuid
    }

    /// Asks DiskArbitration, without the lock, and remembers its answer for `uuid`.
    private func ask(_ question: Question, forKernelUUID uuid: String, mountPoint: String) {
        let answer = lookup(mountPoint)
        let key = answer.map { $0 == Self.noUUID ? uuid : $0 }
        state.withLock { state in
            state.asking[uuid] = nil
            guard let key else { return }
            if state.keys.count >= Self.capacity { state.keys.removeAll() }
            state.keys[uuid] = key
        }
        question.key.withLock { $0 = key }
        question.answered.leave()
    }

    /// Whether `uuid` is one the kernel made up for a mount (version 4), not one made from what
    /// the volume holds (version 3 on FAT): the version is the fifteenth of its 36 characters.
    static func isRandom(_ uuid: String) -> Bool {
        let bytes = uuid.utf8
        return bytes.count == 36 && bytes[bytes.index(bytes.startIndex, offsetBy: 14)] == UInt8(ascii: "4")
    }

    /// DiskArbitration's volume UUID for the volume mounted at `mountPoint`, nil when it gives
    /// none. Asked with the mount point itself: a folder inside the volume gets no disk
    /// [measured]. A session of its own for each question, with no run loop: a question is
    /// asked once for each mount of a FAT volume mounted second.
    private static func diskArbitrationUUID(mountPoint: String) -> String? {
        let url = URL(fileURLWithPath: mountPoint, isDirectory: true) as CFURL
        guard let session = DASessionCreate(kCFAllocatorDefault),
            let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url),
            let description = DADiskCopyDescription(disk) as? [CFString: Any],
            let value = description[kDADiskDescriptionVolumeUUIDKey],
            CFGetTypeID(value as CFTypeRef) == CFUUIDGetTypeID()
        else { return nil }
        return CFUUIDCreateString(kCFAllocatorDefault, (value as! CFUUID)) as String?
    }
}

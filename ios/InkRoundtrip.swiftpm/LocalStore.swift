import Foundation
import PencilKit

/// One page as kept on the iPad.
struct LocalPage: Sendable {
    var pageId: String
    /// Base URL of the server this page belongs to, e.g. "http://192.168.1.20:8765".
    var origin: String
    /// Local revision of `drawing`. Grows by one with every change.
    var revision: Int
    /// Highest revision the server is known to have (0 = none).
    var syncedRevision: Int
    /// The server's own page "rev" for `syncedRevision` (nil = unknown, e.g. an older server.py).
    var syncedServerRev: Int?
    var drawing: PKDrawing
    /// The bytes `drawing` was decoded from (PKDrawing.dataRepresentation()).
    var data: Data

    /// true = this copy has changes the server has not got yet.
    var isDirty: Bool { revision > syncedRevision }
}

/// What the model hands over for writing; encoding happens on the store's own queue.
struct LocalSnapshot: Sendable {
    var pageId: String
    var origin: String
    var revision: Int
    var drawing: PKDrawing
    /// Already-encoded bytes (e.g. the server's "pk"); nil = encode `drawing`.
    var data: Data?
    /// With markSynced: the server's page "rev" this copy corresponds to.
    var serverRev: Int? = nil
}

/// Keeps every page's PencilKit drawing in the app's Documents folder, so ink survives losing the
/// network, the app being killed, or a crash.
///
///   Documents/InkRoundtrip/pages/<id>.board   binary plist: origin, revision, drawing bytes (one atomic file)
///   Documents/InkRoundtrip/pages/<id>.sync    JSON: origin + highest revision the server acknowledged
///   Documents/InkRoundtrip/rescue/            unsynced pages waiting to be put on a new server page
///   Documents/InkRoundtrip/recovery/          raw server JSON whose PencilKit data could not be read
///
/// A page is "dirty" when its .board revision is above its .sync revision. Both files are replaced
/// atomically; any interleaving of the two writes leaves either the right answer or "dirty", and a
/// dirty page is only ever uploaded again (harmless).
///
/// All file work runs on one serial queue, so writes land in the order they were requested and a
/// read always sees every write requested before it.
final class LocalStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "inkroundtrip.localstore", qos: .utility)
    let root: URL
    private let pagesDir: URL
    private let rescueDir: URL
    private let recoveryDir: URL
    /// Queue-only: last revision written per page, so an older write can never replace a newer one.
    private var lastWritten: [String: (origin: String, revision: Int)] = [:]

    private struct PageFile: Codable {
        var format: Int
        var pageId: String
        var origin: String
        var revision: Int
        var savedAt: Date
        var drawing: Data
    }

    private struct SyncFile: Codable {
        var origin: String
        var revision: Int
        /// Server page "rev" of that revision (absent in files written by older versions).
        var serverRev: Int?
    }

    /// false = the folders could not be created or written at launch: nothing can be kept on the iPad.
    let healthy: Bool

    /// `root` is only passed by tests; the app uses Documents/InkRoundtrip, or Application Support/InkRoundtrip
    /// if Documents cannot be written. Never a temporary folder: iOS may empty it, and the next launch
    /// would not look there. If neither works, `healthy` is false and every write reports failure.
    init(root customRoot: URL? = nil) {
        let fm = FileManager.default
        if let customRoot = customRoot {
            root = customRoot
        } else {
            let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
            var candidates = [docs.appendingPathComponent("InkRoundtrip", isDirectory: true)]
            if let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                candidates.append(support.appendingPathComponent("InkRoundtrip", isDirectory: true))
            }
            root = candidates.first(where: { LocalStore.isWritable($0) }) ?? candidates[0]
        }
        pagesDir = root.appendingPathComponent("pages", isDirectory: true)
        rescueDir = root.appendingPathComponent("rescue", isDirectory: true)
        recoveryDir = root.appendingPathComponent("recovery", isDirectory: true)
        var ok = true
        for dir in [pagesDir, rescueDir, recoveryDir] {
            if !LocalStore.isWritable(dir) {
                ok = false
            }
        }
        healthy = ok
    }

    private static func isWritable(_ dir: URL) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let probe = dir.appendingPathComponent(".probe")
            try Data("ok".utf8).write(to: probe, options: [.atomic])
            try? fm.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Paths

    private static func safeName(_ pageId: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return String(pageId.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
    }

    private func pageURL(_ pageId: String) -> URL {
        return pagesDir.appendingPathComponent(Self.safeName(pageId) + ".board")
    }

    private func syncURL(_ pageId: String) -> URL {
        return pagesDir.appendingPathComponent(Self.safeName(pageId) + ".sync")
    }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.string(from: Date())
    }

    // MARK: - Queue-only helpers

    private func readPageFile(_ url: URL) -> PageFile? {
        guard let bytes = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(PageFile.self, from: bytes)
    }

    private func readSync(_ pageId: String) -> SyncFile? {
        guard let bytes = try? Data(contentsOf: syncURL(pageId)) else { return nil }
        return try? JSONDecoder().decode(SyncFile.self, from: bytes)
    }

    private func syncedRevision(for file: PageFile) -> Int {
        guard let sync = readSync(file.pageId), sync.origin == file.origin else { return 0 }
        return sync.revision
    }

    private func syncedServerRev(for file: PageFile) -> Int? {
        guard let sync = readSync(file.pageId), sync.origin == file.origin else { return nil }
        return sync.serverRev
    }

    private func writePageFile(_ file: PageFile, to url: URL) -> Bool {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let bytes = try? encoder.encode(file) else { return false }
        do {
            try bytes.write(to: url, options: [.atomic])
            return true
        } catch {
            return false
        }
    }

    private func writeSync(_ sync: SyncFile, pageId: String) -> Bool {
        guard let bytes = try? JSONEncoder().encode(sync) else { return false }
        do {
            try bytes.write(to: syncURL(pageId), options: [.atomic])
            return true
        } catch {
            return false
        }
    }

    private func performWrite(_ snap: LocalSnapshot, markSynced: Bool) -> Bool {
        if let last = lastWritten[snap.pageId], last.origin == snap.origin, snap.revision <= last.revision {
            // This revision (or a newer one) is already on disk. A revision number always means the same
            // ink, so a second write of it (e.g. the synchronous save when the app leaves the foreground,
            // right after the queued one) only has to wait for the first, which the serial queue does.
            if markSynced && snap.revision == last.revision {
                return writeSync(SyncFile(origin: snap.origin, revision: snap.revision, serverRev: snap.serverRev),
                                 pageId: snap.pageId)
            }
            return true
        }
        let bytes = snap.data ?? snap.drawing.dataRepresentation()
        let file = PageFile(format: 1, pageId: snap.pageId, origin: snap.origin, revision: snap.revision,
                            savedAt: Date(), drawing: bytes)
        guard writePageFile(file, to: pageURL(snap.pageId)) else { return false }
        lastWritten[snap.pageId] = (origin: snap.origin, revision: snap.revision)
        if markSynced {
            return writeSync(SyncFile(origin: snap.origin, revision: snap.revision, serverRev: snap.serverRev),
                             pageId: snap.pageId)
        }
        return true
    }

    private func decodePage(_ file: PageFile) -> LocalPage? {
        guard let drawing = try? PKDrawing(data: file.drawing) else { return nil }
        return LocalPage(pageId: file.pageId, origin: file.origin, revision: file.revision,
                         syncedRevision: syncedRevision(for: file), syncedServerRev: syncedServerRev(for: file),
                         drawing: drawing, data: file.drawing)
    }

    // MARK: - Public API (callable from any thread)

    /// The page as saved on the iPad, or nil if there is none (or it cannot be read).
    func load(_ pageId: String) -> LocalPage? {
        return queue.sync { () -> LocalPage? in
            guard let file = readPageFile(pageURL(pageId)) else { return nil }
            lastWritten[pageId] = (origin: file.origin, revision: file.revision)
            return decodePage(file)
        }
    }

    /// Highest revision this page has had on the iPad, even if its file can no longer be decoded.
    func knownRevision(_ pageId: String) -> Int {
        return queue.sync { () -> Int in
            var n = lastWritten[pageId]?.revision ?? 0
            if let file = readPageFile(pageURL(pageId)) {
                n = max(n, file.revision)
            }
            return n
        }
    }

    /// Writes in the background; `completion` gets false if the file could not be written.
    func write(_ snap: LocalSnapshot, markSynced: Bool = false,
               completion: (@Sendable (Bool) -> Void)? = nil) {
        queue.async {
            let ok = self.performWrite(snap, markSynced: markSynced)
            completion?(ok)
        }
    }

    /// Writes before returning (used when the app is about to be suspended). Because the queue is
    /// serial, this also waits for every write queued before it; if one of those already put this
    /// revision on disk, nothing is written twice.
    @discardableResult
    func writeNow(_ snap: LocalSnapshot, markSynced: Bool = false) -> Bool {
        return queue.sync { performWrite(snap, markSynced: markSynced) }
    }

    /// The server acknowledged `revision` of this page (its own page rev is `serverRev`, if it said).
    func markSynced(pageId: String, origin: String, revision: Int, serverRev: Int?) {
        queue.async {
            if let old = self.readSync(pageId), old.origin == origin, old.revision >= revision {
                return
            }
            _ = self.writeSync(SyncFile(origin: origin, revision: revision, serverRev: serverRev), pageId: pageId)
        }
    }

    /// Page ids on this server that have changes the server has not got, most recently saved first.
    func dirtyPageIds(origin: String) -> [String] {
        return queue.sync { () -> [String] in
            let urls = (try? FileManager.default.contentsOfDirectory(at: pagesDir, includingPropertiesForKeys: nil)) ?? []
            var found: [(String, Date)] = []
            for url in urls where url.pathExtension == "board" {
                guard let file = readPageFile(url), file.origin == origin else { continue }
                if file.revision > syncedRevision(for: file) {
                    found.append((file.pageId, file.savedAt))
                }
            }
            return found.sorted { $0.1 > $1.1 }.map { $0.0 }
        }
    }

    /// Number of pages (any server) with changes not uploaded yet.
    func dirtyPageCount() -> Int {
        return queue.sync { () -> Int in
            let urls = (try? FileManager.default.contentsOfDirectory(at: pagesDir, includingPropertiesForKeys: nil)) ?? []
            var n = 0
            for url in urls where url.pathExtension == "board" {
                if let file = readPageFile(url), file.revision > syncedRevision(for: file) {
                    n += 1
                }
            }
            return n
        }
    }

    // MARK: - Rescue (unsynced ink that has to go to a new page, e.g. after changing server)

    /// Keeps `page` in rescue/ and marks the original as handled, so it is not uploaded twice.
    @discardableResult
    func stashForRescue(_ page: LocalPage) -> Bool {
        return queue.sync { () -> Bool in
            let file = PageFile(format: 1, pageId: page.pageId, origin: page.origin, revision: page.revision,
                                savedAt: Date(), drawing: page.data)
            let url = rescueDir.appendingPathComponent(Self.stamp() + "-" + Self.safeName(page.pageId) + ".board")
            guard writePageFile(file, to: url) else { return false }
            _ = writeSync(SyncFile(origin: page.origin, revision: page.revision, serverRev: nil), pageId: page.pageId)
            return true
        }
    }

    func rescueFiles() -> [URL] {
        return queue.sync { () -> [URL] in
            let urls = (try? FileManager.default.contentsOfDirectory(at: rescueDir, includingPropertiesForKeys: nil)) ?? []
            return urls.filter { $0.pathExtension == "board" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
    }

    func loadRescue(_ url: URL) -> PKDrawing? {
        return queue.sync { () -> PKDrawing? in
            guard let file = readPageFile(url) else { return nil }
            return try? PKDrawing(data: file.drawing)
        }
    }

    /// The rescued ink is safely on a new page (saved on the iPad); drop the rescue copy.
    func finishRescue(_ url: URL) {
        queue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// A rescue file that cannot be read: move it out of the way (kept in recovery/).
    func shelveRescue(_ url: URL) {
        queue.async {
            let dest = self.recoveryDir.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.moveItem(at: url, to: dest)
        }
    }

    // MARK: - Recovery copies

    /// Keeps the server's raw JSON for a page whose PencilKit data could not be read.
    /// `completion` gets false if the copy could not be written.
    func saveRecovery(_ raw: Data, pageId: String, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async {
            let url = self.recoveryDir.appendingPathComponent(Self.stamp() + "-" + Self.safeName(pageId) + ".json")
            do {
                try raw.write(to: url, options: [.atomic])
                completion(true)
            } catch {
                completion(false)
            }
        }
    }
}

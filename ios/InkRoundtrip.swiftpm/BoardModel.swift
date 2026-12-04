import SwiftUI
import UIKit
import PencilKit

enum SaveState {
    case connecting
    case saved
    case saving
    case offline
}

/// Owns the canvas, the current page, saving and overlay polling. Everything runs on the main actor;
/// PNG/JSON encoding, overlay decoding and file writes run in the background.
///
/// Saving has two layers:
///  1. every change is written to the iPad (LocalStore) about 0.3 s later, and at once when the app
///     leaves the foreground, so nothing the user wrote depends on the network;
///  2. the server copy (PNG for the agent + PencilKit data + web strokes) is exported at most once every
///     few seconds, and a failed upload is retried with the same bytes instead of re-encoding.
///
/// Revisions: `version` is the revision on screen, `localVersion` the highest one handed to the iPad's
/// store (not necessarily on disk yet), `savedVersion` the one the server acknowledged. They persist per
/// page (LocalStore), so after a crash the app can tell whether the iPad's copy is newer than the
/// server's. Every save carries this iPad's clientID and the page revision, so the server can refuse
/// an older request that arrives late (see server.py).
@MainActor
final class BoardModel: NSObject, ObservableObject, PKCanvasViewDelegate, PKToolPickerObserver {
    @Published private(set) var serverURL: String
    @Published private(set) var pages: [String] = []
    @Published private(set) var pageId: String? = nil
    @Published private(set) var saveState: SaveState = .connecting
    @Published private(set) var connectProblem: String? = nil
    @Published private(set) var hasOverlay: Bool = false
    @Published private(set) var hasRescue: Bool = false
    @Published private(set) var toast: String? = nil
    /// A page switch / connect is running: editing and navigation buttons are disabled meanwhile.
    @Published private(set) var busy: Bool = false
    /// The iPad itself could not write the page file (should never happen; shown in red).
    @Published private(set) var localFailed: Bool = false
    /// iOS reports that this app may not use the local network (Local Network privacy).
    @Published private(set) var localNetworkDenied: Bool = false
    /// The annotations were made for an older version of this page (the user has changed it since):
    /// they are drawn faded and the button says so.
    @Published private(set) var overlayStale: Bool = false
    @Published var showOverlay: Bool = true {
        didSet {
            canvas.overlayView.isHidden = !showOverlay
            noteActivity()
        }
    }

    let canvas = BoardCanvasView(frame: .zero)

    private let api = BoardAPI()
    private let store = LocalStore()
    private var probe: LocalNetworkProbe? = nil

    // Async results carry these; a result whose generation is stale is dropped.
    /// Bumped when the server changes (or a running connect must be abandoned).
    private var sessionGen = 0
    /// Bumped whenever another page (or no page) is put on the canvas.
    private var pageGen = 0

    // Revisions (see the class comment).
    private var version = 0
    private var localVersion = 0
    private var savedVersion = 0
    /// The server's page "rev" for `savedVersion` (nil = unknown, e.g. an older server.py).
    private var serverRevAtSaved: Int? = nil
    /// This iPad's stable writer id (see AppDefaults.clientIDKey).
    private let clientID: String

    // Server save scheduling.
    private static let saveDebounce: Double = 1.0       // after the last change
    private static let saveMaxWait: Double = 6.0        // while the user keeps writing
    private static let minExportInterval: Double = 4.0  // at most one full PNG export per 4 s
    private var dirtySince: Date? = nil
    private var lastExportStart: Date? = nil
    private var debounceTask: Task<Void, Never>? = nil
    private var inflight: Task<Bool, Never>? = nil
    private var cachedBody: (session: Int, page: Int, version: Int, body: Data)? = nil
    private var failureCount = 0
    private var lastFailureWasNetwork = true
    private var nextRetryAt: Date? = nil

    // Local save scheduling.
    private var localTask: Task<Void, Never>? = nil
    private var localRetryTask: Task<Void, Never>? = nil
    /// Grows with every local write request; only the newest request's result counts (each write is
    /// a full snapshot, so the newest one decides what is on disk).
    private var localAttempt = 0

    // Page loading.
    private var suppressChanges = false
    private var pristine: PKDrawing? = nil
    /// The page on the canvas came from the iPad's own copy while the server was unreachable.
    private var needsConnect = false
    private var pendingServer: String? = nil
    private var reconnecting = false
    private var settingsOpen = false
    private var localDirtySince: Date? = nil
    private var nextConnectAttempt = Date.distantPast
    private var connectFailures = 0

    // Overlay polling.
    private var pollTask: Task<Void, Never>? = nil
    private var polling = false
    private var isActive = true
    private var lastActivity = Date()
    private var overlayEtag: String? = nil
    private var overlayData: Data? = nil
    private var overlayChecked = false
    private var overlayBadShown = false
    /// Page rev the current overlay was made for (X-Ink-Rev), nil = not recorded.
    private var overlayInkRev: Int? = nil
    /// Local revision the current overlay applies to; -1 = an older version than anything on screen;
    /// nil = no overlay. The overlay is stale once `version` is above it.
    private var overlayFor: Int? = nil

    // Networking start and the one window that owns the canvas.
    private var probeStarted = false
    private var lastProbeRun = Date.distantPast
    private var windowOwner: UUID? = nil

    private var toastTask: Task<Void, Never>? = nil
    /// Interface language (AppLanguage raw value). Every view observes the model, so changing it
    /// redraws all text in the new language.
    @Published var languageChoice: String = L.choice.rawValue {
        didSet { UserDefaults.standard.set(languageChoice, forKey: L.key) }
    }
    /// The server said the pairing code is wrong: stop polling until the user enters a new one.
    private var pairingRejected = false
    /// The server is refusing this iPad for a while (too many wrong codes): poll again after this.
    private var pairingBlockedUntil: Date? = nil
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    override init() {
        let stored = UserDefaults.standard.string(forKey: AppDefaults.serverKey) ?? ""
        serverURL = stored.isEmpty ? AppDefaults.defaultServer : stored
        clientID = Self.loadClientID()
        super.init()
        canvas.delegate = self
        canvas.toolObserver = self
        canvas.isUserInteractionEnabled = false   // until a page is loaded
        if !UserDefaults.standard.bool(forKey: AppDefaults.toolsInitialisedKey) {
            if canvas.selectMonolineOnce() {
                UserDefaults.standard.set(true, forKey: AppDefaults.toolsInitialisedKey)
            }
        }
        if !store.healthy {
            localFailed = true
            showToast(L.t("iPad 本机存储不可用：笔迹只在屏幕上和电脑上，先别关 App", "Storage on the iPad is unavailable: the ink is only on screen and on the computer, so keep the app open"))
        }
        probe = LocalNetworkProbe { status in
            Task { @MainActor [weak self] in
                self?.localNetworkStatus(status)
            }
        }
        // iOS only asks for the Local Network permission while the app is in the foreground.
        if UIApplication.shared.applicationState != .background {
            runProbe()
        }
        startPolling()
        Task { await self.connect() }
    }

    private static func loadClientID() -> String {
        if let id = UserDefaults.standard.string(forKey: AppDefaults.clientIDKey), !id.isEmpty {
            return id
        }
        let id = "ipad-" + UUID().uuidString
        UserDefaults.standard.set(id, forKey: AppDefaults.clientIDKey)
        return id
    }

    /// Starts the Bonjour browse (at most every 20 s): it triggers the permission prompt if iOS has not
    /// asked yet, and says when the permission is off.
    private func runProbe() {
        probeStarted = true
        let now = Date()
        guard now.timeIntervalSince(lastProbeRun) > 20 else { return }
        lastProbeRun = now
        probe?.run()
    }

    private func localNetworkStatus(_ status: LocalNetworkProbe.Status) {
        switch status {
        case .denied:
            if !localNetworkDenied {
                localNetworkDenied = true
            }
            setProblem(BoardAPI.localNetworkAdvice)
        case .browserReady:
            // Not proof of permission, but a good moment to try again (e.g. the user just tapped Allow).
            if localNetworkDenied {
                localNetworkDenied = false
            }
            if pageId == nil || needsConnect {
                retryConnect()
            }
        case .unknown:
            break
        }
    }

    // MARK: - One window

    /// The canvas is a single UIView with a single tool picker, so only one window may show it.
    /// The first window to appear owns it; any other window shows a short note and asks to be closed.
    func claimWindow(_ token: UUID) -> Bool {
        if windowOwner == nil || windowOwner == token {
            windowOwner = token
            return true
        }
        return false
    }

    func releaseWindow(_ token: UUID) {
        if windowOwner == token {
            windowOwner = nil
        }
    }

    // MARK: - Display helpers

    var pageLabel: String {
        guard let id = pageId else { return "—" }
        if let index = pages.firstIndex(of: id) {
            return "\(id) · \(index + 1)/\(pages.count)"
        }
        return id
    }

    /// "第 3 / 5 页" for the page switcher.
    var pagePosition: String {
        guard let id = pageId else { return "—" }
        if let index = pages.firstIndex(of: id) {
            return L.t("第 \(index + 1) / \(pages.count) 页", "Page \(index + 1) / \(pages.count)")
        }
        return L.t("离线", "Offline")
    }

    var statusText: String {
        if localFailed {
            return L.t("本机存储失败", "Saving on iPad failed")
        }
        switch saveState {
        case .connecting:
            return L.t("连接中", "Connecting")
        case .saved:
            return L.t("已保存", "Saved")
        case .saving:
            return L.t("保存中", "Saving")
        case .offline:
            return pageId == nil ? L.t("未连接", "Not connected") : L.t("未连接·已存本机", "Offline · saved on iPad")
        }
    }

    /// Label of the annotation button.
    var overlayLabel: String {
        return overlayStale ? L.t("旧批注", "Old marks") : L.t("批注", "Marks")
    }

    /// One line for the settings page.
    func localSummary() -> String {
        let n = store.dirtyPageCount()
        if n == 0 {
            return L.t("每一笔先存在 iPad 上，再传到电脑。现在没有待上传的页。", "Every stroke is saved on the iPad first, then sent to the computer. Nothing is waiting to upload.")
        }
        return L.t("每一笔先存在 iPad 上，再传到电脑。有 \(n) 页还没传上去，连上后会自动传。", "Every stroke is saved on the iPad first, then sent to the computer. \(n) page(s) are waiting and will upload once connected.")
    }

    private func setState(_ state: SaveState) {
        if saveState != state {
            saveState = state
        }
    }

    private func setProblem(_ text: String?) {
        if connectProblem != text {
            connectProblem = text
        }
    }

    private var currentBase: URL? {
        return BoardAPI.baseURL(from: serverURL)
    }

    // MARK: - Tool picker (the system picker is the only source of truth for tools)

    /// The settings sheet is opening: let go of the focus so the tool picker does not float over it.
    func releaseFocus() {
        settingsOpen = true
        _ = canvas.resignFirstResponder()
    }

    /// Give the canvas the focus back after a sheet or an alert took it, so the tool picker and
    /// Apple Pencil double-tap work again.
    func reclaimToolPicker() {
        settingsOpen = false
        DispatchQueue.main.async { [weak self] in
            self?.canvas.focus()
        }
    }

    private func focusCanvasIfAllowed() {
        if pageId != nil && !settingsOpen {
            canvas.focus()
        }
    }

    // PKToolPickerObserver
    func toolPickerVisibilityDidChange(_ toolPicker: PKToolPicker) {
        canvas.updateObscuredInset()
    }

    func toolPickerFramesObscuredDidChange(_ toolPicker: PKToolPicker) {
        canvas.updateObscuredInset()
    }

    // MARK: - Undo / redo / clear

    func undo() {
        guard !busy, pageId != nil, let manager = canvas.undoManager, manager.canUndo else { return }
        manager.undo()
    }

    func redo() {
        guard !busy, pageId != nil, let manager = canvas.undoManager, manager.canRedo else { return }
        manager.redo()
    }

    /// Clearing is undoable: the old drawing is registered with the canvas's undo manager.
    func clearPage() {
        guard !busy, pageId != nil else { return }
        let old = canvas.drawing
        if old.strokes.isEmpty { return }
        registerDrawingUndo(old)
        canvas.drawing = PKDrawing()
        noteDrawingChanged()
    }

    private func registerDrawingUndo(_ previous: PKDrawing) {
        canvas.undoManager?.registerUndo(withTarget: self) { model in
            model.restoreDrawing(previous)
        }
    }

    private func restoreDrawing(_ drawing: PKDrawing) {
        guard !busy, pageId != nil else { return }
        // Registering while undoing puts this on the redo stack, and the other way round.
        registerDrawingUndo(canvas.drawing)
        canvas.drawing = drawing
        noteDrawingChanged()
    }

    // MARK: - PKCanvasViewDelegate

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        canvas.keepOverlayOnTop()
        if suppressChanges { return }
        if let loaded = pristine {
            // The first callback after loading a page may just be the load itself.
            pristine = nil
            if canvasView.drawing == loaded { return }
        }
        noteDrawingChanged()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        canvas.updateContentGeometry()
    }

    // MARK: - Saving

    private func noteDrawingChanged() {
        guard pageId != nil else { return }
        pristine = nil
        version += 1
        if dirtySince == nil {
            dirtySince = Date()
        }
        noteActivity()
        scheduleLocalSave()
        if failureCount == 0 {
            setState(.saving)
        }
        scheduleServerSave()
        if overlayFor != nil && !overlayStale {
            refreshOverlayStale(announce: true)   // a comparison per stroke; publishes only on the flip
        }
    }

    private func scheduleLocalSave() {
        let now = Date()
        if localDirtySince == nil {
            localDirtySince = now
        }
        // 0.3 s after the last change, but never more than 2 s behind while the user keeps writing.
        let overdue = now.timeIntervalSince(localDirtySince ?? now) > 2
        if overdue {
            saveLocalNow(sync: false)
            return
        }
        localTask?.cancel()
        localTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 300_000_000)
            } catch {
                return
            }
            guard let self = self, !Task.isCancelled else { return }
            self.localTask = nil
            self.saveLocalNow(sync: false)
        }
    }

    /// Writes the page on screen to the iPad. Not sync: only if it changed since the last request, in
    /// the background. sync (the app is leaving the foreground, or ink is about to be set aside): always
    /// goes through the store's serial queue and returns only once this revision is really on disk (or
    /// failed). If an earlier queued write already holds this revision, the store only waits for it.
    private func saveLocalNow(sync: Bool) {
        localTask?.cancel()
        localTask = nil
        guard let id = pageId, let base = currentBase else { return }
        guard sync || version > localVersion else { return }
        let revision = version
        let page = pageGen
        let snap = LocalSnapshot(pageId: id, origin: base.absoluteString, revision: revision,
                                 drawing: canvas.drawing, data: nil)
        localAttempt += 1
        let attempt = localAttempt
        localVersion = max(localVersion, revision)
        localDirtySince = nil
        if sync {
            localWriteFinished(store.writeNow(snap), revision: revision, page: page, attempt: attempt)
        } else {
            store.write(snap) { ok in
                Task { @MainActor [weak self] in
                    self?.localWriteFinished(ok, revision: revision, page: page, attempt: attempt)
                }
            }
        }
    }

    /// Hands the server's copy of a freshly opened page to the store (it is already on screen).
    private func writeLocalCache(_ snap: LocalSnapshot) {
        localAttempt += 1
        let attempt = localAttempt
        let page = pageGen
        let revision = snap.revision
        store.write(snap, markSynced: true) { ok in
            Task { @MainActor [weak self] in
                self?.localWriteFinished(ok, revision: revision, page: page, attempt: attempt)
            }
        }
    }

    private func localWriteFinished(_ ok: Bool, revision: Int, page: Int, attempt: Int) {
        // Only the newest request on this page counts: it is a full snapshot, and the serial queue
        // has already run every older one before it.
        guard page == pageGen, attempt == localAttempt else { return }
        if ok {
            if localFailed {
                localFailed = false
            }
            return
        }
        localVersion = min(localVersion, revision - 1)   // this revision is not on disk: write it again
        if !localFailed {
            localFailed = true
            showToast(L.t("iPad 本机存储失败，先别关 App", "Saving on the iPad failed: keep the app open"))   // once, not on every stroke
        }
        localRetryTask?.cancel()
        localRetryTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
            } catch {
                return
            }
            guard let self = self, !Task.isCancelled, page == self.pageGen else { return }
            self.localRetryTask = nil
            self.saveLocalNow(sync: false)
        }
    }

    private func scheduleServerSave(after explicit: Double? = nil) {
        let now = Date()
        var delay: Double
        if let explicit = explicit {
            delay = explicit
        } else {
            let waited = dirtySince.map { now.timeIntervalSince($0) } ?? 0
            delay = waited > Self.saveMaxWait ? 0 : Self.saveDebounce
            if let last = lastExportStart {
                delay = max(delay, Self.minExportInterval - now.timeIntervalSince(last))
            }
            if failureCount > 0, let retry = nextRetryAt {
                // Offline: do not export a new PNG for every stroke; wait for the retry slot.
                delay = max(delay, retry.timeIntervalSince(now))
            }
        }
        delay = max(0, delay)
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            if delay > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                } catch {
                    return
                }
            }
            guard let self = self, !Task.isCancelled else { return }
            self.debounceTask = nil
            if self.version > self.savedVersion {
                self.startSaveTask()
            }
        }
    }

    @discardableResult
    private func startSaveTask() -> Task<Bool, Never> {
        if let running = inflight {
            return running
        }
        let task = Task { [weak self] () -> Bool in
            guard let self = self else { return false }
            return await self.performSave()
        }
        inflight = task
        return task
    }

    private func performSave() async -> Bool {
        defer { inflight = nil }
        var staleRetries = 2
        while true {
            guard let id = pageId, let base = currentBase else { return false }
            let session = sessionGen
            let page = pageGen
            let savingVersion = version
            var body: Data? = nil
            if let cached = cachedBody, cached.session == session, cached.page == page, cached.version == savingVersion {
                body = cached.body   // retry: same revision, same bytes (same requestID), no second export
            } else {
                let snapshot = canvas.drawing
                let meta = SaveMeta(clientID: clientID, clientRevision: savingVersion, requestID: UUID().uuidString)
                lastExportStart = Date()
                body = await Task.detached(priority: .utility) { () -> Data? in
                    return InkCodec.makeSaveBody(snapshot, meta: meta)
                }.value
                if let body = body {
                    cachedBody = (session: session, page: page, version: savingVersion, body: body)
                }
            }
            var ok = false
            var ack: SaveAck? = nil
            var staleAt: Int?? = nil    // .some = the server said "stale" (with its clientRevision, if any)
            var problem: String? = L.t("导出图片失败", "Could not export the page image")
            var networkError = false
            if let body = body {
                do {
                    let answer = try await api.saveInk(base: base, id: id, body: body)
                    // Only an ACK for exactly this revision counts (an older server.py sends none).
                    if let accepted = answer.clientRevision, accepted != savingVersion {
                        throw BoardError.badResponse
                    }
                    ack = answer
                    ok = true
                    problem = nil
                } catch BoardError.stale(let serverRevision) {
                    staleAt = .some(serverRevision)
                    problem = BoardAPI.describe(BoardError.stale(serverRevision))
                } catch {
                    problem = BoardAPI.describe(error)
                    networkError = BoardAPI.isNetworkError(error)
                }
            }
            guard session == sessionGen, page == pageGen, id == pageId else { return ok }
            if staleAt != nil && staleRetries == 0 {
                problem = L.t("服务器一直说这一页的版本旧，先停一下再试（笔迹在 iPad 上）", "The server keeps saying this page's version is old; pausing before the next try (the ink is safe on the iPad)")
            }
            if let serverRevision = staleAt, staleRetries > 0 {
                // The server already holds this revision number (or a higher one) from this iPad, e.g.
                // the iPad's copy was lost and numbering restarted, or a write landed whose answer never
                // came back. What is on screen is the newest: number it above the server's and send again.
                staleRetries -= 1
                let floor = (serverRevision ?? savingVersion) + 1
                if version < floor {
                    version = floor
                    saveLocalNow(sync: false)   // the new number goes into the iPad copy as well
                    refreshOverlayStale(announce: false)
                }
                cachedBody = nil
                continue
            }
            if ok {
                failureCount = 0
                nextRetryAt = nil
                cachedBody = nil
                if savingVersion >= savedVersion {
                    savedVersion = savingVersion
                    if let rev = ack?.rev {
                        serverRevAtSaved = rev
                    }
                }
                store.markSynced(pageId: id, origin: base.absoluteString, revision: savingVersion, serverRev: ack?.rev)
                setProblem(nil)
                if localNetworkDenied {
                    localNetworkDenied = false
                }
                if version > savedVersion {
                    if saveState != .offline { setState(.saving) }
                    scheduleServerSave()      // the user kept writing while this was in flight
                } else {
                    setState(.saved)
                    dirtySince = nil
                }
            } else {
                failureCount += 1
                lastFailureWasNetwork = networkError
                if !networkError {
                    cachedBody = nil   // refused by the server: export afresh next time
                }
                let wait = min(20.0, 3.0 * pow(2.0, Double(min(failureCount, 4) - 1)))
                nextRetryAt = Date().addingTimeInterval(wait)
                setState(.offline)
                setProblem(problem)
                scheduleServerSave(after: wait)   // keep retrying; the ink is safe on the iPad
            }
            return ok
        }
    }

    /// Saves to the iPad and the server now and waits. false = the server does not have it yet.
    func flushSave() async -> Bool {
        saveLocalNow(sync: false)
        debounceTask?.cancel()
        debounceTask = nil
        if let running = inflight {
            _ = await running.value
            debounceTask?.cancel()
            debounceTask = nil
        }
        guard pageId != nil else { return true }
        if version > savedVersion {
            let task = startSaveTask()
            _ = await task.value
            debounceTask?.cancel()
            debounceTask = nil
        }
        if version > savedVersion {
            scheduleServerSave(after: 3)
            return false
        }
        return true
    }

    // MARK: - Transactions (connect, page switch, server switch)

    /// While busy the canvas takes no ink, so nothing can be written onto a page that is being replaced.
    private func beginBusy() -> Bool {
        guard !busy else { return false }
        busy = true
        canvas.isUserInteractionEnabled = false
        return true
    }

    private func endBusy() {
        busy = false
        canvas.isUserInteractionEnabled = pageId != nil
        focusCanvasIfAllowed()   // the tool picker follows the canvas being first responder
        if pendingServer != nil {
            Task { await self.applyPendingServer() }
        }
    }

    // MARK: - Connecting and pages

    func retryConnect() {
        nextConnectAttempt = Date.distantPast
        Task { await self.connect() }
    }

    func connect() async {
        guard let base = currentBase else {
            setState(.offline)
            setProblem(serverURL.isEmpty
                       ? L.t("先在设置（齿轮）里填电脑上 server.py --lan 打印的地址和配对码", "Open Settings (gear) and enter the address and pairing code that server.py --lan printed on the computer")
                       : L.t("服务器地址格式不对", "Invalid server address"))
            return
        }
        if pageId != nil && needsConnect {
            // The user is writing on the iPad's copy: check the Mac without locking the canvas.
            await reconnectQuietly(base: base)
            return
        }
        await connectAndOpen(base: base)
    }

    /// The page on screen came from the iPad while offline. If the Mac answers and has this page,
    /// keep everything on screen and upload; only otherwise fall back to a full connect.
    private func reconnectQuietly(base: URL) async {
        guard !reconnecting, !busy else { return }
        reconnecting = true
        let session = sessionGen
        var fullConnect = false
        do {
            let list = try await api.listPages(base: base)
            reconnecting = false
            guard session == sessionGen, !busy, let current = pageId else { return }
            connectFailures = 0
            if localNetworkDenied {
                localNetworkDenied = false
            }
            if list.contains(current) {
                pages = list
                if version > savedVersion {
                    // The user wrote while offline: the iPad's copy wins, upload it.
                    needsConnect = false
                    setProblem(nil)
                    networkCameBack(force: true)
                } else if beginBusy() {
                    // Nothing new on the iPad: take the server's copy in case it changed meanwhile.
                    // Recovery is only over once that worked; otherwise stay in "needs connect" and
                    // try again on a later tick (never show "saved" over a copy we could not check).
                    do {
                        try await open(current, base: base, session: session, keepIfSame: true)
                    } catch {
                        if session == sessionGen {
                            connectFailures += 1
                            setState(.offline)
                            setProblem(BoardAPI.describe(error))
                        }
                        endBusy()
                        return
                    }
                    guard session == sessionGen else {
                        endBusy()
                        return
                    }
                    needsConnect = false
                    setProblem(nil)
                    endBusy()
                    networkCameBack(force: true)
                } else {
                    return
                }
                if !store.rescueFiles().isEmpty && beginBusy() {
                    await processRescues(base: base, session: session)
                    endBusy()
                }
            } else {
                fullConnect = true
            }
        } catch {
            reconnecting = false
            guard session == sessionGen else { return }
            connectFailures += 1
            setProblem(BoardAPI.describe(error))
            noteNetworkPermissionError(error)
        }
        if fullConnect {
            await connectAndOpen(base: base)
        }
    }

    private func connectAndOpen(base: URL) async {
        guard beginBusy() else { return }
        defer { endBusy() }
        let session = sessionGen
        let origin = base.absoluteString
        if pageId == nil {
            setState(.connecting)
        }
        do {
            var list = try await api.listPages(base: base)
            guard session == sessionGen else { return }
            if list.isEmpty {
                let created = try await api.createPage(base: base)
                guard session == sessionGen else { return }
                list = created.pages
            }
            guard let newest = list.last else {
                throw BoardError.badResponse
            }
            pages = list
            setProblem(nil)
            connectFailures = 0
            if localNetworkDenied {
                localNetworkDenied = false
            }
            if let current = pageId, list.contains(current) {
                // Opened from the iPad's own copy while offline: keep it on screen and upload.
                needsConnect = false
                networkCameBack(force: true)
            } else {
                var target = newest
                if let last = UserDefaults.standard.string(forKey: AppDefaults.lastPageKey), list.contains(last) {
                    target = last
                }
                if let dirty = store.dirtyPageIds(origin: origin).first(where: { list.contains($0) }) {
                    target = dirty   // ink that never reached the server comes first
                }
                try await open(target, base: base, session: session)
                needsConnect = false
            }
            await processRescues(base: base, session: session)
        } catch {
            guard session == sessionGen else { return }
            connectFailures += 1
            setProblem(BoardAPI.describe(error))
            noteNetworkPermissionError(error)
            if pageId == nil && openOffline(origin: origin) {
                needsConnect = true
                showToast(L.t("连不上电脑，先写在 iPad 上，连上后自动上传", "Cannot reach the computer: keep writing, it uploads once connected"))
            }
            setState(.offline)
        }
    }

    /// A failure that may be the Local Network permission: run the browse again (throttled) so iOS can
    /// ask, or so we learn it is off.
    private func noteNetworkPermissionError(_ error: Error) {
        switch error {
        case RawHTTPError.localNetworkDenied, RawHTTPError.maybeLocalNetworkDenied:
            runProbe()
        default:
            break
        }
    }

    /// No server: put the last page (or an unsynced one) from the iPad's own copy on the canvas.
    private func openOffline(origin: String) -> Bool {
        var candidates = store.dirtyPageIds(origin: origin)
        if let last = UserDefaults.standard.string(forKey: AppDefaults.lastPageKey) {
            candidates.insert(last, at: 0)
        }
        for id in candidates {
            if let local = store.load(id), local.origin == origin {
                if !pages.contains(id) {
                    pages = [id]
                }
                commitPage(id: id, drawing: local.drawing, revision: local.revision, synced: local.syncedRevision,
                           serverRev: local.syncedServerRev)
                return true
            }
        }
        return false
    }

    /// Loads page `id` and puts it on the canvas. The iPad's copy wins if it has unsynced changes.
    /// keepIfSame: the page is already on screen; leave it alone if the server has exactly the same.
    /// Throws (and leaves the canvas as it is) if ink that exists only on the iPad could not be set
    /// aside first.
    private func open(_ id: String, base: URL, session: Int, keepIfSame: Bool = false) async throws {
        let origin = base.absoluteString
        let local = store.load(id)
        if let local = local, local.isDirty {
            if local.origin == origin {
                if keepIfSame && id == pageId {
                    return
                }
                try replacingCurrentPage(with: id)
                commitPage(id: id, drawing: local.drawing, revision: local.revision, synced: local.syncedRevision,
                           serverRev: local.syncedServerRev)
                showToast(L.t("找回了 iPad 上还没传上去的笔迹，正在上传", "Found ink on the iPad that was not uploaded yet; uploading"))
                return
            }
            // Unsynced ink from another server address shares this file: keep it for a new page first.
            // If that copy cannot be written, do not touch the file at all.
            guard store.stashForRescue(local) else {
                throw PreservationError.rescueFailed
            }
            hasRescue = true
        }
        let doc = try await api.loadInk(base: base, id: id)
        guard session == sessionGen else { throw CancellationError() }
        var drawing = PKDrawing()
        var pkBytes: Data? = nil
        if let doc = doc {
            let decoded = InkCodec.decode(doc)
            drawing = decoded.drawing
            pkBytes = decoded.pkData
            if decoded.pkUnreadable {
                // Only open the simplified version once the server's original is backed up, so a save
                // from here can never be the only thing left of it.
                let backedUp = await saveRecovery(doc.raw, pageId: id)
                guard session == sessionGen else { throw CancellationError() }
                guard backedUp else { throw PreservationError.backupFailed }
                showToast(L.t("这一页的原始笔迹读不出来，先用简化笔迹打开（原文件已备份在 iPad）", "This page's ink data cannot be read; opened a simplified version (the original is backed up on the iPad)"))
            }
        }
        let serverRev = doc?.rev
        // Above anything this page ever had on the iPad, so the write is never taken for an old one.
        var revision = (local?.revision ?? store.knownRevision(id)) + 1
        var cache: LocalSnapshot? = nil
        if let local = local, local.origin == origin, !local.isDirty, let pk = pkBytes, local.data == pk {
            revision = local.revision   // the iPad already has exactly this
            if keepIfSame && id == pageId && version == local.revision {
                if let rev = serverRev, savedVersion == version {
                    serverRevAtSaved = rev
                }
                return
            }
        } else {
            cache = LocalSnapshot(pageId: id, origin: origin, revision: revision, drawing: drawing, data: pkBytes,
                                  serverRev: serverRev)
        }
        try replacingCurrentPage(with: id)
        commitPage(id: id, drawing: drawing, revision: revision, synced: revision, serverRev: serverRev, cache: cache)
    }

    private func saveRecovery(_ raw: Data, pageId: String) async -> Bool {
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            store.saveRecovery(raw, pageId: pageId) { ok in
                continuation.resume(returning: ok)
            }
        }
    }

    /// Another page is about to replace the one on screen: if that one has ink the server never got
    /// (normally flushSave already sent it), keep it for a new page instead of dropping it. Throws if
    /// that copy could not be written; the caller then leaves the canvas alone.
    private func replacingCurrentPage(with id: String) throws {
        if let current = pageId, current != id, !stashCurrentIfUnsynced() {
            throw PreservationError.rescueFailed
        }
    }

    /// Replaces what is on the canvas. Only called inside a transaction (busy).
    /// cache: the server's copy to keep on the iPad (written after the page is on screen).
    private func commitPage(id: String, drawing: PKDrawing, revision: Int, synced: Int, serverRev: Int?,
                            cache: LocalSnapshot? = nil) {
        let samePage = (id == pageId)
        pageGen += 1
        localDirtySince = nil
        debounceTask?.cancel()
        debounceTask = nil
        localTask?.cancel()
        localTask = nil
        localRetryTask?.cancel()
        localRetryTask = nil
        cachedBody = nil
        failureCount = 0
        nextRetryAt = nil
        suppressChanges = true
        canvas.drawing = drawing
        suppressChanges = false
        pristine = drawing
        canvas.undoManager?.removeAllActions()   // undo must not reach into the previous page

        pageId = id
        version = revision
        localVersion = revision
        savedVersion = synced
        serverRevAtSaved = serverRev
        dirtySince = nil
        if !pages.contains(id) {
            pages.append(id)
        }
        UserDefaults.standard.set(id, forKey: AppDefaults.lastPageKey)
        if let cache = cache {
            writeLocalCache(cache)
        }
        if !samePage {
            resetOverlay()
            canvas.scrollToTop()
        } else {
            refreshOverlayStale(announce: false)   // same page, new content: the overlay may be for the old one
        }
        canvas.keepOverlayOnTop()
        noteActivity()
        if version > savedVersion {
            dirtySince = Date()
            setState(.saving)
            scheduleServerSave(after: 0.2)
        } else {
            setState(.saved)
        }
        Task { await self.pollOverlay() }
    }

    /// Before the page on screen is replaced without having been saved to the server: keep its ink
    /// for a new page (the iPad copy is written first). false = the rescue copy could not be written;
    /// the caller must then keep this page on screen.
    @discardableResult
    private func stashCurrentIfUnsynced() -> Bool {
        guard let id = pageId, let base = currentBase, version > savedVersion else { return true }
        saveLocalNow(sync: true)
        let drawing = canvas.drawing
        let page = LocalPage(pageId: id, origin: base.absoluteString, revision: version, syncedRevision: savedVersion,
                             syncedServerRev: serverRevAtSaved, drawing: drawing, data: drawing.dataRepresentation())
        guard store.stashForRescue(page) else {
            localFailed = true
            showToast(L.t("没传上去的笔迹另存失败，先不切换（笔迹还在屏幕上和 iPad 里）", "Could not set aside the unsynced ink, so nothing was switched (the ink is still on screen and on the iPad)"))
            return false
        }
        hasRescue = true
        savedVersion = version   // handed over to the rescue copy
        return true
    }

    /// Puts ink kept in rescue/ onto new pages of this server.
    private func processRescues(base: URL, session: Int) async {
        let files = store.rescueFiles()
        if files.isEmpty {
            hasRescue = false
            return
        }
        hasRescue = true
        for url in files {
            guard session == sessionGen else { return }
            guard let drawing = store.loadRescue(url) else {
                store.shelveRescue(url)
                continue
            }
            guard await flushSave() else { return }
            do {
                let created = try await api.createPage(base: base)
                guard session == sessionGen else { return }
                pages = created.pages
                try await open(created.id, base: base, session: session)
                suppressChanges = true
                canvas.drawing = drawing
                suppressChanges = false
                pristine = nil
                noteDrawingChanged()
                saveLocalNow(sync: true)
                if !localFailed {
                    store.finishRescue(url)
                }
                showToast(L.t("没传上去的笔迹已放到新页 \(created.id)", "Unsynced ink moved to new page \(created.id)"))
            } catch is CancellationError {
                return
            } catch {
                showToast(L.t("没传上去的笔迹还在 iPad 上，连上后再放", "Unsynced ink stays on the iPad and will be placed once connected"))
                return
            }
        }
        hasRescue = !store.rescueFiles().isEmpty
    }

    func goPrevious() {
        Task { await self.step(-1) }
    }

    func goNext() {
        Task { await self.step(1) }
    }

    func newPage() {
        Task { await self.createAndOpenPage() }
    }

    private func step(_ delta: Int) async {
        if needsConnect {
            showToast(L.t("还没连上电脑，暂时不能翻页（这一页照常写，已存在 iPad 上）", "Not connected to the computer yet, so pages cannot be switched (keep writing here; it is saved on the iPad)"))
            return
        }
        guard pageId != nil, let base = currentBase, beginBusy() else { return }
        defer { endBusy() }
        let session = sessionGen
        if let list = try? await api.listPages(base: base), !list.isEmpty, session == sessionGen {
            pages = list
        }
        guard session == sessionGen, let id = pageId else { return }
        guard let index = pages.firstIndex(of: id) else {
            showToast(L.t("这一页不在电脑的页列表里", "This page is not in the computer's page list"))
            return
        }
        let target = index + delta
        guard target >= 0 && target < pages.count else {
            showToast(delta < 0 ? L.t("已经是第一页", "Already on the first page") : L.t("已经是最后一页", "Already on the last page"))
            return
        }
        guard await flushSave() else {
            showToast(L.t("还没传到电脑，先别翻页（笔迹已存在 iPad 上）", "Not uploaded to the computer yet, so stay on this page for now (the ink is saved on the iPad)"))
            return
        }
        guard session == sessionGen else { return }
        do {
            try await open(pages[target], base: base, session: session)
        } catch is CancellationError {
            return
        } catch {
            showToast(L.t("打开失败：", "Could not open: ") + BoardAPI.describe(error))
        }
    }

    private func createAndOpenPage() async {
        if needsConnect {
            showToast(L.t("还没连上电脑，暂时不能开新页（这一页照常写，已存在 iPad 上）", "Not connected to the computer yet, so no new page (keep writing here; it is saved on the iPad)"))
            return
        }
        guard pageId != nil, let base = currentBase, beginBusy() else { return }
        defer { endBusy() }
        let session = sessionGen
        guard await flushSave() else {
            showToast(L.t("还没传到电脑，先别开新页（笔迹已存在 iPad 上）", "Not uploaded to the computer yet, so no new page for now (the ink is saved on the iPad)"))
            return
        }
        guard session == sessionGen else { return }
        do {
            let created = try await api.createPage(base: base)
            guard session == sessionGen else { return }
            pages = created.pages
            try await open(created.id, base: base, session: session)
            showToast(L.t("新页 \(created.id)", "New page \(created.id)"))
        } catch is CancellationError {
            return
        } catch {
            showToast(L.t("新建失败：", "Could not create a page: ") + BoardAPI.describe(error))
        }
    }

    // MARK: - Server address

    /// `force`: reconnect even if the address is unchanged (e.g. the pairing code changed).
    func applyServer(_ text: String, force: Bool = false) {
        pairingRejected = false        // the user just confirmed the settings: try again
        pairingBlockedUntil = nil
        guard let url = BoardAPI.baseURL(from: text) else {
            showToast(L.t("地址格式不对，例：\(AppDefaults.exampleServer)", "Invalid address, for example \(AppDefaults.exampleServer)"))
            return
        }
        let normalized = url.absoluteString
        if normalized == serverURL {
            pendingServer = nil
            // Same server: only reconnect if nothing is open, or if the pairing code changed.
            if pageId == nil || force {
                retryConnect()
            }
            return
        }
        pendingServer = normalized
        // Anything still running against the old address is abandoned (its results are dropped);
        // if a connect / page switch is running, endBusy() applies the new address when it returns.
        sessionGen += 1
        if busy {
            return
        }
        Task { await self.applyPendingServer() }
    }

    private func applyPendingServer() async {
        guard let normalized = pendingServer, beginBusy() else { return }
        pendingServer = nil
        var saved = true
        if pageId != nil {
            saved = await flushSave()   // last chance to save on the old server
        }
        if !saved && !stashCurrentIfUnsynced() {
            // The unsynced ink could not be set aside (it goes onto a new page of the new server).
            // Stay on the old server with this page on screen; nothing is replaced.
            endBusy()
            return
        }
        sessionGen += 1
        serverURL = normalized
        UserDefaults.standard.set(normalized, forKey: AppDefaults.serverKey)
        resetPage()
        busy = false
        if pendingServer != nil {
            await applyPendingServer()
            return
        }
        retryConnect()
    }

    private func resetPage() {
        pageGen += 1
        debounceTask?.cancel()
        debounceTask = nil
        localTask?.cancel()
        localTask = nil
        localRetryTask?.cancel()
        localRetryTask = nil
        cachedBody = nil
        failureCount = 0
        nextRetryAt = nil
        pageId = nil
        pages = []
        needsConnect = false
        canvas.isUserInteractionEnabled = false
        suppressChanges = true
        canvas.drawing = PKDrawing()
        suppressChanges = false
        pristine = nil
        canvas.undoManager?.removeAllActions()
        version = 0
        localVersion = 0
        savedVersion = 0
        serverRevAtSaved = nil
        dirtySince = nil
        resetOverlay()
        setState(.connecting)
    }

    // MARK: - Overlay polling

    /// The user wrote, a page opened, the app came back, or new annotations arrived: poll fast again.
    private func noteActivity() {
        lastActivity = Date()
    }

    /// 1.5 s while the user is working, slower when nothing has happened for a while.
    private func pollInterval() -> Double {
        if pageId == nil || needsConnect {
            return 1.5   // tick() itself spaces out connect attempts
        }
        let idle = Date().timeIntervalSince(lastActivity)
        var interval = idle < 45 ? 1.5 : (idle < 180 ? 3 : 5)
        if !showOverlay || saveState == .offline {
            interval = max(interval, 5)   // hidden overlay, or the Mac is not answering anyway
        }
        return interval
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval = self?.pollInterval() ?? 1.5
                do {
                    try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                } catch {
                    return
                }
                guard let self = self else { return }
                await self.tick()
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func tick() async {
        guard isActive, !busy else { return }
        if pageId == nil || needsConnect {
            let now = Date()
            if now >= nextConnectAttempt {
                // 4.5 s at first, then up to every 15 s while the Mac stays unreachable.
                let wait = min(15.0, 4.5 * pow(1.5, Double(min(connectFailures, 4))))
                nextConnectAttempt = now.addingTimeInterval(wait)
                await connect()
            }
            if pageId == nil || busy {
                return
            }
        }
        await pollOverlay()
    }

    private func resetOverlay() {
        overlayEtag = nil
        overlayData = nil
        overlayChecked = false
        overlayBadShown = false
        overlayInkRev = nil
        overlayFor = nil
        canvas.overlayView.image = nil
        if hasOverlay {
            hasOverlay = false
        }
        refreshOverlayStale(announce: false)
    }

    /// Which local revision annotations made for server rev `inkRev` belong to.
    private func overlayTarget(inkRev: Int?) -> Int {
        guard let ink = inkRev, let known = serverRevAtSaved else {
            return version   // not recorded (older annotate.py/server.py): assume what is on screen now
        }
        if ink == known {
            return savedVersion          // made for exactly what the server had of this page
        }
        if ink < known {
            return -1                    // made for an older version than anything on screen
        }
        return version                   // the server is ahead of what we know: take it as current
    }

    /// Marks the overlay as old once the page changed after the version it was made for.
    private func refreshOverlayStale(announce: Bool) {
        let stale: Bool
        if let target = overlayFor, hasOverlay {
            stale = version > target
        } else {
            stale = false
        }
        guard stale != overlayStale else { return }
        overlayStale = stale
        // Never fade: annotations stay at full strength (hide them with the 批注 button); the
        // button label and dot colour say they are old.
        canvas.overlayView.alpha = 1
    }

    private func pollOverlay() async {
        guard !polling, !pairingRejected, let id = pageId, let base = currentBase else { return }
        if let until = pairingBlockedUntil, Date() < until { return }
        polling = true
        defer { polling = false }
        let session = sessionGen
        let page = pageGen
        do {
            let result = try await api.fetchOverlay(base: base, id: id, etag: overlayEtag)
            guard session == sessionGen, page == pageGen else { return }
            switch result {
            case .notModified(let inkRev):
                if hasOverlay && inkRev != overlayInkRev {
                    overlayInkRev = inkRev
                    overlayFor = overlayTarget(inkRev: inkRev)
                    refreshOverlayStale(announce: false)
                }
            case .missing:
                overlayEtag = nil
                overlayInkRev = nil
                overlayFor = nil
                if overlayData != nil {
                    overlayData = nil
                    canvas.overlayView.image = nil
                    hasOverlay = false
                }
                refreshOverlayStale(announce: false)
            case .image(let data, let etag, let inkRev):
                if data == overlayData {
                    overlayEtag = etag
                    if inkRev != overlayInkRev {
                        overlayInkRev = inkRev
                        overlayFor = overlayTarget(inkRev: inkRev)
                        refreshOverlayStale(announce: false)
                    }
                } else {
                    let image = await Self.decodeOverlay(data)
                    guard session == sessionGen, page == pageGen else { return }
                    if let image = image {
                        // Only now is this version of the overlay accepted.
                        let announce = overlayChecked
                        overlayEtag = etag
                        overlayData = data
                        overlayInkRev = inkRev
                        overlayFor = overlayTarget(inkRev: inkRev)
                        canvas.overlayView.image = image
                        canvas.keepOverlayOnTop()
                        if !hasOverlay {
                            hasOverlay = true
                        }
                        refreshOverlayStale(announce: false)
                        noteActivity()
                        if announce {
                            showToast(L.t("批注已更新", "Marks updated"))
                        }
                    } else {
                        overlayEtag = nil   // try this file again on the next poll
                        if !overlayBadShown {
                            overlayBadShown = true
                            showToast(L.t("批注图片读不出来，稍后再试", "Could not read the marks image; will retry"))
                        }
                    }
                }
            }
            overlayChecked = true
            networkCameBack(force: false)
        } catch BoardError.unauthorized {
            guard session == sessionGen, page == pageGen else { return }
            pairingRejected = true     // polling again with the same code would only lock this iPad out
            setState(.offline)
            setProblem(BoardAPI.describe(BoardError.unauthorized))
        } catch BoardError.rateLimited {
            guard session == sessionGen, page == pageGen else { return }
            pairingBlockedUntil = Date().addingTimeInterval(60)
            setState(.offline)
            setProblem(BoardAPI.describe(BoardError.rateLimited))
        } catch {
            guard session == sessionGen, page == pageGen else { return }
            if inflight == nil {
                setState(.offline)
            }
        }
    }

    /// Decodes the overlay PNG off the main thread, ready to draw.
    private nonisolated static func decodeOverlay(_ data: Data) async -> UIImage? {
        return await Task.detached(priority: .utility) { () -> UIImage? in
            guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else {
                return nil
            }
            return image.preparingForDisplay() ?? image
        }.value
    }

    /// The server answered: upload what is waiting.
    private func networkCameBack(force: Bool) {
        // The page came from the iPad's copy while offline and has not been checked against the
        // server yet: a successful poll must not turn that into "saved".
        guard !needsConnect else { return }
        if !force && saveState != .offline {
            return
        }
        if version > savedVersion {
            guard inflight == nil else { return }
            if failureCount == 0 {
                // Only a poll had failed: save on the normal schedule (keeps the export throttle).
                setState(.saving)
                scheduleServerSave()
            } else if force || lastFailureWasNetwork {
                // A save failed because the Mac was unreachable and now it answers. A GET that works
                // does not prove the POST will: an ordinary poll waits for the back-off slot and the
                // export throttle; only a real reconnect (force) skips the back-off.
                if !force, let retry = nextRetryAt, Date() < retry {
                    return
                }
                if force {
                    nextRetryAt = nil
                }
                setState(.saving)
                scheduleServerSave()
            }
        } else {
            setProblem(nil)
            setState(.saved)
        }
    }

    // MARK: - App lifecycle and toasts

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isActive = true
            noteActivity()
            if !probeStarted {
                runProbe()
            }
            if pollTask == nil {
                startPolling()
            }
            nextConnectAttempt = Date.distantPast
            focusCanvasIfAllowed()
            Task { await self.tick() }
        case .inactive:
            saveLocalNow(sync: true)
        case .background:
            isActive = false
            saveLocalNow(sync: true)
            stopPolling()
            beginBackgroundUpload()
        @unknown default:
            break
        }
    }

    /// Ask iOS for a little time to get the last change to the server; the iPad copy is already written.
    private func beginBackgroundUpload() {
        guard pageId != nil, version > savedVersion, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "InkRoundtrip upload") { [weak self] in
            self?.endBackgroundUpload()
        }
        Task {
            _ = await self.flushSave()
            self.endBackgroundUpload()
        }
    }

    private func endBackgroundUpload() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 2_600_000_000)
            } catch {
                return
            }
            self?.toast = nil
        }
    }
}

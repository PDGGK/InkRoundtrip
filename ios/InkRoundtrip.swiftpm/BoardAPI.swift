import Foundation
import UIKit
import Network

enum BoardError: Error {
    case http(Int)
    case badResponse
    /// 409: the server already has this revision (or a newer one) from this iPad under another request
    /// id. Carries the clientRevision the server has, so the app can number its next save above it.
    case stale(Int?)
    /// 409 for any other reason (e.g. the page belongs to the iPad app and the request had no pk).
    case conflict(String)
    /// 401: missing or wrong pairing code.
    case unauthorized
    /// 429: too many wrong pairing codes from this iPad in the last minute.
    case rateLimited
}

/// Why a page was not replaced (nothing was lost: the ink stays on screen and on the iPad).
enum PreservationError: Error {
    /// Unsynced ink had to be set aside in rescue/ first, and that write failed.
    case rescueFailed
    /// The page's PencilKit data cannot be read and the backup of the server's copy failed.
    case backupFailed
}

/// What the server said when it accepted a save.
struct SaveAck {
    /// The server's page "rev" after this write (nil = older server.py without revisions).
    var rev: Int?
    /// The clientRevision the server recorded (nil = older server.py).
    var clientRevision: Int?
    var requestID: String?
}

enum OverlayResult {
    /// Unchanged image; inkRev = the page rev the annotations were made for (nil = not recorded).
    case notModified(inkRev: Int?)
    case missing
    case image(Data, etag: String?, inkRev: Int?)
}

/// One stroke in the web board's JSON format: {"c": "#111111", "w": 2.2, "pts": [[x, y, p], ...]}.
struct WebStroke {
    var color: String
    var width: Double
    var points: [CGPoint]
}

/// What GET /api/ink/<id> returns, reduced to what the app needs.
struct InkDoc {
    var pkData: Data?
    /// true = the JSON has a "pk" field but it is not valid base64.
    var pkInvalid: Bool
    var strokes: [WebStroke]
    /// The server's page "rev" (nil = older server.py).
    var rev: Int?
    /// The response body as received (kept so a page that cannot be read can be backed up).
    var raw: Data
}

/// HTTP client for server.py, over RawHTTP (Network.framework, so App Transport Security cannot block it).
/// Every call throws on network errors and on unexpected status codes.
struct BoardAPI {
    /// "192.168.1.20:8765" or "http://192.168.1.20:8765/board.html" -> http://192.168.1.20:8765
    /// Only plain http (RawHTTP does not do TLS) and ports 1-65535; a path, query or fragment is dropped,
    /// so a copied web board link still gives the server root. nil = not usable, said before anything changes.
    static func baseURL(from text: String) -> URL? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty {
            return nil
        }
        if !s.contains("://") {
            s = "http://" + s
        }
        guard let parsed = URLComponents(string: s), parsed.scheme?.lowercased() == "http",
              let host = parsed.host, !host.isEmpty, parsed.user == nil, parsed.password == nil else {
            return nil
        }
        if let port = parsed.port, !(1...65535).contains(port) {
            return nil
        }
        var clean = URLComponents()
        clean.scheme = "http"
        clean.host = host
        clean.port = parsed.port
        return clean.url
    }

    /// A short Chinese explanation of why a request failed, followed by the raw error.
    static func describe(_ error: Error) -> String {
        if let e = error as? BoardError {
            switch e {
            case .http(let code):
                return L.t("服务器回了错误 \(code)", "Server error \(code)")
            case .badResponse:
                return L.t("服务器回的内容不对（地址是不是填错了？）", "Unexpected reply from the server (is the address right?)")
            case .stale:
                return L.t("服务器上已经有这一页更新的版本（来自这台 iPad），正在换个版本号重传", "The server already has a newer version of this page from this iPad; retrying with a new version number")
            case .conflict(let text):
                return L.t("服务器拒绝了这次保存：\(text)", "The server refused this save: \(text)")
            case .unauthorized:
                return L.t("配对码没填或不对：在设置（齿轮）里填电脑上 server.py 打印的配对码", "Pairing code missing or wrong: in Settings (gear), enter the code server.py printed on the computer")
            case .rateLimited:
                return L.t("配对码错了太多次，服务器暂时拒绝这台 iPad：等一分钟再试", "Too many wrong pairing codes: the server is refusing this iPad for a minute")
            }
        }
        if let e = error as? PreservationError {
            switch e {
            case .rescueFailed:
                return L.t("没传上去的笔迹要先另存一份，但 iPad 写文件失败，所以先不换页（笔迹还在屏幕上和 iPad 里）", "Unsynced ink has to be set aside first, but the iPad could not write the file, so the page was not switched (the ink is still on screen and on the iPad)")
            case .backupFailed:
                return L.t("这一页的原始笔迹读不出来，备份也没写成功，先不打开这一页", "This page's ink data cannot be read and the backup failed, so the page was not opened")
            }
        }
        if let e = error as? RawHTTPError {
            switch e {
            case .badURL:
                return L.t("服务器地址格式不对（要 http://，例如 \(AppDefaults.exampleServer)）", "Invalid server address (use http://, for example \(AppDefaults.exampleServer))")
            case .timedOut:
                return L.t("连接超时：电脑上 server.py 没开，或 iPad 和电脑不在同一个 Wi-Fi", "Timed out: server.py is not running on the computer, or the iPad and computer are on different Wi-Fi networks")
            case .localNetworkDenied(let raw):
                return localNetworkAdvice + L.t("（\(raw)）", " (\(raw))")
            case .maybeLocalNetworkDenied(let raw):
                return L.t("iPad 说网络不可用（POSIX 50）。如果 Wi-Fi 正常，多半是本地网络权限没开：", "The iPad says the network is down (POSIX 50). If Wi-Fi works, local network access is probably off: ") + localNetworkSteps + L.t("（\(raw)）", " (\(raw))")
            case .badResponse:
                return L.t("服务器回的内容看不懂（地址或端口填错了？）", "Cannot read the server's reply (wrong address or port?)")
            case .network(let nw):
                return describe(nw) + L.t("（\(nw.debugDescription)）", " (\(nw.debugDescription))")
            }
        }
        if error is CancellationError {
            return L.t("请求被取消", "Request cancelled")
        }
        let ns = error as NSError
        return L.t("连不上服务器（\(ns.domain) \(ns.code)：\(ns.localizedDescription)）", "Cannot reach the server (\(ns.domain) \(ns.code): \(ns.localizedDescription))")
    }

    static var localNetworkAdvice: String { L.t("iOS 不让这个 App 访问本地网络：屏幕上有询问弹窗就点「允许」；以前点过「不允许」就", "iOS is blocking local network access for this app. If a prompt is on screen, tap Allow. If you tapped Don't Allow before, ") + localNetworkSteps }

    static var localNetworkSteps: String { L.t("到 设置 → 隐私与安全性 → 本地网络，打开这个 App 对应的开关（名字可能是 InkRoundtrip 或 Swift Playgrounds），再回来点「重试」", "go to Settings → Privacy & Security → Local Network, turn on this app (it may be listed as InkRoundtrip or Swift Playgrounds), then come back and tap Retry") }

    private static func describe(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED:
                return L.t("连不上：电脑上 server.py 没在跑，或端口不对", "Connection refused: server.py is not running on the computer, or the port is wrong")
            case .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN:
                return L.t("到不了这台电脑：iPad 和电脑不在同一个网络，或地址错了", "Cannot reach the computer: the iPad and computer are on different networks, or the address is wrong")
            case .ENETDOWN:
                return L.t("iPad 现在没有可用的网络（Wi-Fi 关了？）", "The iPad has no network right now (is Wi-Fi off?)")
            case .ETIMEDOUT:
                return L.t("连接超时：电脑没开 server.py，或不在同一个 Wi-Fi", "Timed out: server.py is not running, or the devices are on different Wi-Fi networks")
            case .ECONNRESET, .EPIPE:
                return L.t("连接被断开", "Connection dropped")
            default:
                return L.t("网络错误 POSIX \(code.rawValue)", "Network error POSIX \(code.rawValue)")
            }
        case .dns:
            return L.t("找不到这个主机名（.local 名字不对？改用 IP 地址试试）", "Host name not found (wrong .local name? try the IP address)")
        default:
            return L.t("网络错误", "Network error")
        }
    }

    /// true = the request never got an HTTP answer (as opposed to the server refusing it).
    static func isNetworkError(_ error: Error) -> Bool {
        return error is RawHTTPError || error is NWError || error is URLError
    }

    /// Every request carries the pairing code; 401 and 429 become errors before any caller looks.
    private func request(_ method: String, _ url: URL, headers: [String: String] = [:], body: Data? = nil,
                         timeout: Double = 8) async throws -> HTTPResponse {
        var all = headers
        all["X-Board-Token"] = Pairing.code
        let response = try await RawHTTP.send(method, url: url, headers: all, body: body, timeout: timeout)
        if response.status == 401 {
            throw BoardError.unauthorized
        }
        if response.status == 429 {
            throw BoardError.rateLimited
        }
        return response
    }

    /// Short timeout: on the LAN the answer takes milliseconds, and when the Mac is unreachable the app
    /// should fall back to the iPad's own copy quickly.
    func listPages(base: URL) async throws -> [String] {
        let response = try await request("GET", base.appendingPathComponent("api/pages"), timeout: 3)
        guard response.status == 200 else {
            throw BoardError.http(response.status)
        }
        guard let list = try? JSONSerialization.jsonObject(with: response.body) as? [String] else {
            throw BoardError.badResponse
        }
        return list
    }

    func createPage(base: URL) async throws -> (id: String, pages: [String]) {
        let response = try await request("POST", base.appendingPathComponent("api/pages"),
                                         headers: ["Content-Type": "application/json"], body: Data("{}".utf8))
        guard response.status == 200 || response.status == 201 else {
            throw BoardError.http(response.status)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              let id = obj["id"] as? String else {
            throw BoardError.badResponse
        }
        let pages = (obj["pages"] as? [String]) ?? [id]
        return (id: id, pages: pages)
    }

    /// nil means the page has never been saved (404).
    func loadInk(base: URL, id: String) async throws -> InkDoc? {
        let response = try await request("GET", base.appendingPathComponent("api/ink/\(id)"))
        if response.status == 404 {
            return nil
        }
        guard response.status == 200 else {
            throw BoardError.http(response.status)
        }
        return try InkCodec.parseInkDoc(response.body)
    }

    func saveInk(base: URL, id: String, body: Data) async throws -> SaveAck {
        let response = try await request("POST", base.appendingPathComponent("api/ink/\(id)"),
                                         headers: ["Content-Type": "application/json"], body: body, timeout: 15)
        let obj = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        if response.status == 409 {
            if let obj = obj, obj["stale"] as? Bool == true {
                throw BoardError.stale(Self.int(obj["clientRevision"]))
            }
            throw BoardError.conflict((obj?["error"] as? String) ?? "409")
        }
        guard response.status == 200 else {
            throw BoardError.http(response.status)
        }
        guard let obj = obj, let ok = obj["ok"] as? Bool, ok else {
            throw BoardError.badResponse
        }
        return SaveAck(rev: Self.int(obj["rev"]), clientRevision: Self.int(obj["clientRevision"]),
                       requestID: obj["requestID"] as? String)
    }

    /// A JSON integer (not a boolean), or nil.
    private static func int(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.intValue
    }

    func fetchOverlay(base: URL, id: String, etag: String?) async throws -> OverlayResult {
        var headers: [String: String] = [:]
        if let etag = etag {
            headers["If-None-Match"] = etag
        }
        let response = try await request("GET", base.appendingPathComponent("overlay/\(id).png"), headers: headers)
        var inkRev: Int? = nil
        if let text = response.headers["x-ink-rev"], let n = Int(text), n >= 0 {
            inkRev = n
        }
        switch response.status {
        case 304:
            return .notModified(inkRev: inkRev)
        case 404:
            return .missing
        case 200:
            return .image(response.body, etag: response.headers["etag"], inkRev: inkRev)
        default:
            throw BoardError.http(response.status)
        }
    }
}

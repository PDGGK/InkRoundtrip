import Foundation
import Network

/// Browses for the Bonjour type declared in Package.swift (`_inkroundtrip._tcp`, NSBonjourServices).
/// A local network operation while the app is in the foreground is what makes iOS ask for the
/// Local Network permission (if it has not asked yet), and a browser that waits with
/// kDNSServiceErr_PolicyDenied is iOS saying the permission is off. `.browserReady` only means the
/// browse is registered: it is a hint to retry the connection, not proof of permission (server.py
/// does not advertise this type; finding nothing is normal). It stops itself after a short while.
final class LocalNetworkProbe: @unchecked Sendable {
    enum Status: Sendable {
        case unknown
        case browserReady
        case denied
    }

    private let queue = DispatchQueue(label: "inkroundtrip.lnprobe")
    private var browser: NWBrowser? = nil
    private var generation = 0
    private let onStatus: @Sendable (Status) -> Void

    init(onStatus: @escaping @Sendable (Status) -> Void) {
        self.onStatus = onStatus
    }

    /// (Re)starts a browse for up to `seconds`.
    func run(seconds: Double = 12) {
        queue.async {
            self.browser?.cancel()
            self.generation += 1
            let gen = self.generation
            let params = NWParameters()
            params.includePeerToPeer = false
            let browser = NWBrowser(for: .bonjour(type: "_inkroundtrip._tcp", domain: nil), using: params)
            browser.stateUpdateHandler = { [weak self] state in
                // A browser from an earlier run must not report into the current one.
                guard let self = self, self.generation == gen else { return }
                switch state {
                case .ready:
                    self.onStatus(.browserReady)
                case .waiting(let error), .failed(let error):
                    if case .dns(let code) = error, code == -65570 {   // kDNSServiceErr_PolicyDenied
                        self.onStatus(.denied)
                    }
                default:
                    break
                }
            }
            browser.browseResultsChangedHandler = { _, _ in }
            self.browser = browser
            browser.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + seconds) {
                guard self.generation == gen else { return }
                self.browser?.cancel()
                self.browser = nil
            }
        }
    }
}

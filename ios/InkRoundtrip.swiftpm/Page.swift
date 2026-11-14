import UIKit

/// Fixed logical page. Saved PNG pixels == these coordinates == overlay PNG pixels.
enum PageSize {
    static let width: CGFloat = 1400
    static let height: CGFloat = 2000
    static let size = CGSize(width: 1400, height: 2000)
    static let rect = CGRect(x: 0, y: 0, width: 1400, height: 2000)
}

/// Pen colours match the web board (board.html): INK #111111, BLUE #1d4ed8.
enum InkStyle {
    static let black = UIColor(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 17.0 / 255.0, alpha: 1)
    static let blue = UIColor(red: 29.0 / 255.0, green: 78.0 / 255.0, blue: 216.0 / 255.0, alpha: 1)
    /// Width of the black monoline pen selected on first launch (page points; the page is 1400 wide).
    /// After that the system tool picker remembers whatever the user picks.
    static let defaultWidth: Double = 2.0
    /// Width the web board uses when a stroke has no usable width.
    static let webDefaultWidth: Double = 2.2
}

enum AppDefaults {
    /// No default: the address is whatever `server.py --lan` prints on the user's Mac.
    static let defaultServer = ""
    static let exampleServer = "http://192.168.1.20:8765"
    static let serverKey = "serverURL"
    /// Pairing code printed by server.py, sent as X-Board-Token with every request.
    static let tokenKey = "pairingCode"
    static let lastPageKey = "lastPage"
    /// The tool picker saves its state (tools, colours, widths) under this name.
    static let toolPickerAutosaveName = "InkRoundtrip.systemToolPicker"
    /// Set once the black monoline pen has been selected on first launch.
    static let toolsInitialisedKey = "systemToolsInitialised"
    /// This iPad's stable writer id, sent with every save so the server can refuse a late, older
    /// request from the same iPad (it never changes once created).
    static let clientIDKey = "clientID"
}

enum Pairing {
    /// "abcd-efgh " -> "ABCDEFGH" (the server ignores dashes and case too).
    static func normalize(_ text: String) -> String {
        let kept = text.uppercased().unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
        return String(String.UnicodeScalarView(kept))
    }

    static var code: String {
        return UserDefaults.standard.string(forKey: AppDefaults.tokenKey) ?? ""
    }

    /// Stores the code; true if it changed.
    @discardableResult
    static func save(_ text: String) -> Bool {
        let new = normalize(text)
        let changed = new != code
        UserDefaults.standard.set(new, forKey: AppDefaults.tokenKey)
        return changed
    }
}

/// Interface language: follows the system until the user picks one in Settings.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system, zh, en
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: return L.t("跟随系统", "System")
        case .zh: return "中文"
        case .en: return "English"
        }
    }
}

enum L {
    static let key = "appLanguage"

    static var choice: AppLanguage {
        return AppLanguage(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .system
    }

    static var isChinese: Bool {
        switch choice {
        case .zh: return true
        case .en: return false
        case .system: return (Locale.preferredLanguages.first ?? "en").lowercased().hasPrefix("zh")
        }
    }

    /// The Chinese or the English text, by the current language.
    static func t(_ zh: String, _ en: String) -> String {
        return isChinese ? zh : en
    }
}

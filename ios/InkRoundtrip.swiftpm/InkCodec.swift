import Foundation
import UIKit
import PencilKit

/// Who is writing which revision; sent with every save (see server.py, POST /api/ink).
struct SaveMeta: Sendable {
    /// Stable id of this iPad (UserDefaults, created once).
    var clientID: String
    /// The page revision this body holds; only ever grows for a page on this iPad.
    var clientRevision: Int
    /// New for every exported body; a retry resends the same bytes and so the same id.
    var requestID: String
}

/// Converts between PencilKit drawings and what server.py stores.
/// Everything here is free of shared state, so the save path can run it off the main thread.
enum InkCodec {

    // MARK: - server JSON -> drawing

    static func parseInkDoc(_ data: Data) throws -> InkDoc {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BoardError.badResponse
        }
        var pkData: Data? = nil
        var pkInvalid = false
        if let pk = obj["pk"] as? String, !pk.isEmpty {
            pkData = Data(base64Encoded: pk)
            pkInvalid = (pkData == nil)
        } else if let raw = obj["pk"], !(raw is NSNull), !(raw is String) {
            pkInvalid = true
        }
        var strokes: [WebStroke] = []
        if let raw = obj["strokes"] as? [Any] {
            for item in raw {
                guard let dict = item as? [String: Any], let pts = dict["pts"] as? [Any] else {
                    continue
                }
                var points: [CGPoint] = []
                points.reserveCapacity(pts.count)
                for p in pts {
                    guard let pair = p as? [Any], pair.count >= 2,
                          let x = number(pair[0]), let y = number(pair[1]),
                          x.isFinite, y.isFinite else {
                        continue
                    }
                    points.append(CGPoint(x: x, y: y))
                }
                if points.isEmpty {
                    continue
                }
                let color = (dict["c"] as? String) ?? "#111111"
                var width = number(dict["w"]) ?? InkStyle.webDefaultWidth
                if !(width > 0) || !width.isFinite {
                    width = InkStyle.webDefaultWidth
                }
                strokes.append(WebStroke(color: color, width: width, points: points))
            }
        }
        var rev: Int? = nil
        if let n = obj["rev"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.intValue >= 0 {
            rev = n.intValue
        }
        return InkDoc(pkData: pkData, pkInvalid: pkInvalid, strokes: strokes, rev: rev, raw: data)
    }

    private static func number(_ value: Any?) -> Double? {
        if let n = value as? NSNumber {
            return n.doubleValue
        }
        return nil
    }

    /// Result of turning a server page into a drawing.
    struct Decoded {
        var drawing: PKDrawing
        /// The PencilKit bytes the drawing came from (nil = rebuilt from the web board's strokes).
        var pkData: Data?
        /// true = the page had PencilKit data that could not be read; the strokes were used instead.
        var pkUnreadable: Bool
    }

    /// Prefer the lossless PencilKit data; fall back to the web board's strokes, and say so when
    /// PencilKit data was present but unreadable (so the caller can back the original up).
    static func decode(_ doc: InkDoc) -> Decoded {
        if let pk = doc.pkData {
            if let drawing = try? PKDrawing(data: pk) {
                return Decoded(drawing: drawing, pkData: pk, pkUnreadable: false)
            }
            return Decoded(drawing: drawing(fromWebStrokes: doc.strokes), pkData: nil, pkUnreadable: true)
        }
        return Decoded(drawing: drawing(fromWebStrokes: doc.strokes), pkData: nil, pkUnreadable: doc.pkInvalid)
    }

    static func drawing(fromWebStrokes list: [WebStroke]) -> PKDrawing {
        var strokes: [PKStroke] = []
        strokes.reserveCapacity(list.count)
        let now = Date()
        for item in list {
            let w = CGFloat(min(max(item.width, 0.5), 30))
            let color = color(fromHex: item.color) ?? InkStyle.black
            var points: [PKStrokePoint] = []
            points.reserveCapacity(item.points.count + 1)
            for (i, p) in item.points.enumerated() {
                points.append(strokePoint(at: p, index: i, width: w))
            }
            if points.count == 1 {
                // A single control point draws nothing; make it a tiny dot.
                let p = item.points[0]
                points.append(strokePoint(at: CGPoint(x: p.x + 0.5, y: p.y), index: 1, width: w))
            }
            let path = PKStrokePath(controlPoints: points, creationDate: now)
            let ink = PKInk(.monoline, color: color)
            strokes.append(PKStroke(ink: ink, path: path, transform: .identity, mask: nil))
        }
        return PKDrawing(strokes: strokes)
    }

    private static func strokePoint(at location: CGPoint, index: Int, width: CGFloat) -> PKStrokePoint {
        return PKStrokePoint(location: location,
                             timeOffset: TimeInterval(index) * 0.008,
                             size: CGSize(width: width, height: width),
                             opacity: 1,
                             force: 1,
                             azimuth: 0,
                             altitude: CGFloat.pi / 2)
    }

    // MARK: - drawing -> server JSON

    /// Body for POST /api/ink/<id>: {"strokes": [...], "png": "data:image/png;base64,...", "pk": "<base64>",
    /// "clientID": ..., "clientRevision": n, "requestID": ...}.
    static func makeSaveBody(_ drawing: PKDrawing, meta: SaveMeta) -> Data? {
        guard let png = renderPNG(drawing) else {
            return nil
        }
        let body: [String: Any] = [
            "strokes": webStrokes(from: drawing),
            "png": "data:image/png;base64," + png.base64EncodedString(),
            "pk": drawing.dataRepresentation().base64EncodedString(),
            "clientID": meta.clientID,
            "clientRevision": meta.clientRevision,
            "requestID": meta.requestID
        ]
        return try? JSONSerialization.data(withJSONObject: body, options: [])
    }

    /// 1400 x 2000 pixel PNG, ink over white. Pixel (x, y) == page point (x, y).
    static func renderPNG(_ drawing: PKDrawing) -> Data? {
        let rect = PageSize.rect
        var inkImage: UIImage? = nil
        // Render in light mode, otherwise PencilKit turns black ink white when the iPad is in dark mode.
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            inkImage = drawing.image(from: rect, scale: 1)
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: rect.size, format: format)
        let png = renderer.pngData { context in
            UIColor.white.setFill()
            context.fill(rect)
            inkImage?.draw(in: rect)
        }
        return png
    }

    /// An approximate copy in the web board's stroke format (centre lines, one width). The web board
    /// shows iPad pages read-only from the PNG, so this is only a fallback; it still follows the pixel
    /// eraser: a stroke cut by the eraser is exported as its visible pieces (maskedPathRanges), never
    /// as the whole original path, so erased ink cannot come back in any viewer.
    static func webStrokes(from drawing: PKDrawing) -> [[String: Any]] {
        var out: [[String: Any]] = []
        out.reserveCapacity(drawing.strokes.count)
        for stroke in drawing.strokes {
            let transform = stroke.transform
            let colour = hex(stroke.ink.color)

            func points(_ slice: PKStrokePath.InterpolatedSlice) -> [[Double]] {
                var pts: [[Double]] = []
                for point in slice {
                    let q = point.location.applying(transform)
                    let x = Double(q.x), y = Double(q.y)
                    guard x.isFinite, y.isFinite else { continue }
                    pts.append([round1(x), round1(y), 0.5])
                }
                return pts
            }

            var pieces: [[[Double]]] = []
            if stroke.mask == nil {
                var pts = points(stroke.path.interpolatedPoints(by: .distance(2)))
                if pts.isEmpty {
                    for point in stroke.path {
                        let q = point.location.applying(transform)
                        if q.x.isFinite && q.y.isFinite {
                            pts.append([round1(Double(q.x)), round1(Double(q.y)), 0.5])
                        }
                    }
                }
                pieces.append(pts)
            } else {
                // Each visible range is its own stroke, so no line is drawn across an erased gap.
                // No visible range = fully erased = nothing.
                for range in stroke.maskedPathRanges {
                    pieces.append(points(stroke.path.interpolatedPoints(in: range, by: .distance(2))))
                }
            }
            for pts in pieces where !pts.isEmpty {
                out.append([
                    "c": colour,
                    "w": InkStyle.webDefaultWidth,
                    "pts": pts
                ])
            }
        }
        return out
    }

    private static func round1(_ v: Double) -> Double {
        return (v * 10).rounded() / 10
    }

    // MARK: - colours

    static func hex(_ color: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        let resolved = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        guard resolved.getRed(&r, green: &g, blue: &b, alpha: &a) else {
            return "#111111"
        }
        func part(_ v: CGFloat) -> String {
            let n = Int((min(max(v, 0), 1) * 255).rounded())
            let s = String(n, radix: 16)
            return s.count == 1 ? "0" + s : s
        }
        return "#" + part(r) + part(g) + part(b)
    }

    static func color(fromHex text: String) -> UIColor? {
        var s = text.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") {
            s.removeFirst()
        }
        if s.count == 3 {
            s = s.map { "\($0)\($0)" }.joined()
        }
        guard s.count == 6, let v = UInt32(s, radix: 16) else {
            return nil
        }
        return UIColor(red: CGFloat((v >> 16) & 0xff) / 255,
                       green: CGFloat((v >> 8) & 0xff) / 255,
                       blue: CGFloat(v & 0xff) / 255,
                       alpha: 1)
    }
}

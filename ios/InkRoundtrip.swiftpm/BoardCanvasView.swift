import UIKit
import PencilKit

/// PKCanvasView showing one fixed 1400 x 2000 page, plus the annotation overlay image on top,
/// driven by the system tool picker (the same PKToolPicker Notes and Freeform use).
///
/// PKCanvasView is a UIScrollView and zooms its own drawing. contentSize is kept at
/// page size x zoomScale (as in Apple's PencilKit sample), and the overlay image view is a
/// plain subview whose frame is page size x zoomScale, so it scrolls and zooms with the ink.
final class BoardCanvasView: PKCanvasView {
    let overlayView = UIImageView()
    /// System tool picker: pen, monoline, marker, pencil, crayon, fountain pen, watercolour,
    /// eraser (pixel / whole stroke), lasso, ruler, colours, widths, Apple Pencil double-tap.
    let toolPicker: PKToolPicker
    /// Gets tool picker callbacks too (the model, for the bottom inset).
    weak var toolObserver: PKToolPickerObserver?

    /// Thin grey outline of the 1400 x 2000 page, so the user can see where the page (and the saved PNG) ends.
    private let pageFrameView = UIView()
    private var fittedWidth: CGFloat = 0
    /// zoomScale that fitted the page to the width at the last width change (0 = never laid out).
    private var fitScale: CGFloat = 0
    private var fitScheduled = false
    private var pickerAttached = false
    /// Height at the bottom covered by a docked tool picker (0 while it floats).
    private var bottomObscured: CGFloat = 0

    override init(frame: CGRect) {
        toolPicker = BoardCanvasView.makeToolPicker()
        super.init(frame: frame)
        backgroundColor = .white
        isOpaque = true
        overrideUserInterfaceStyle = .light
        drawingPolicy = .pencilOnly
        contentInsetAdjustmentBehavior = .never
        alwaysBounceVertical = true
        minimumZoomScale = 0.3
        maximumZoomScale = 3
        contentSize = PageSize.size

        overlayView.isUserInteractionEnabled = false
        overlayView.contentMode = .scaleToFill
        overlayView.backgroundColor = .clear
        overlayView.isOpaque = false
        // Draw above PencilKit's own views whatever order they are added in.
        overlayView.layer.zPosition = 1000
        addSubview(overlayView)

        pageFrameView.isUserInteractionEnabled = false
        pageFrameView.backgroundColor = .clear
        pageFrameView.layer.borderColor = UIColor(white: 0.75, alpha: 1).cgColor
        pageFrameView.layer.borderWidth = 1
        pageFrameView.layer.zPosition = 999
        addSubview(pageFrameView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    // MARK: - Tool picker

    /// The system's own tool picker with its default tools (the same set as Freeform and Notes).
    private static func makeToolPicker() -> PKToolPicker {
        let picker = PKToolPicker()
        // Only Apple Pencil draws (fingers scroll and zoom), so hide the "draw with finger" switch.
        picker.showsDrawingPolicyControls = false
        picker.overrideUserInterfaceStyle = .light
        picker.colorUserInterfaceStyle = .light
        picker.stateAutosaveName = AppDefaults.toolPickerAutosaveName
        return picker
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        if !pickerAttached {
            pickerAttached = true
            // Adding the canvas as an observer also gives it the picker's current tool.
            toolPicker.addObserver(self)
            if let observer = toolObserver {
                toolPicker.addObserver(observer)
            }
            // Always shown while the canvas has the focus. With the picker showing, PencilKit itself handles
            // Apple Pencil double-tap (switch to eraser and back, or whatever Settings > Apple Pencil says).
            toolPicker.setVisible(true, forFirstResponder: self)
        }
        focus()
        // SwiftUI may still be moving the view into place; try again on the next run loop turn.
        DispatchQueue.main.async { [weak self] in
            self?.focus()
        }
    }

    /// Makes the canvas first responder, which shows the tool picker.
    func focus() {
        guard window != nil, !isFirstResponder else { return }
        becomeFirstResponder()
    }

    /// First launch only: start with the monoline pen (even line width, good for maths).
    /// true = selected; the caller only then records that this was done.
    func selectMonolineOnce() -> Bool {
        #if compiler(>=6.0)
        if #available(iOS 18.0, *) {
            for item in toolPicker.toolItems {
                if let ink = item as? PKToolPickerInkingItem, ink.inkingTool.inkType == .monoline {
                    toolPicker.selectedToolItemIdentifier = ink.identifier
                    tool = ink.inkingTool
                    return true
                }
            }
            return false
        }
        #endif
        let ink = PKInkingTool(.monoline, color: InkStyle.black, width: CGFloat(InkStyle.defaultWidth))
        toolPicker.selectedTool = ink
        tool = ink
        return true
    }

    /// The picker moved or docked: keep the bottom of the page reachable above it.
    func updateObscuredInset() {
        let rect = toolPicker.frameObscured(in: self)
        var covered: CGFloat = 0
        if !rect.isNull && !rect.isEmpty {
            covered = max(0, bounds.maxY - rect.minY)
        }
        if abs(covered - bottomObscured) > 0.5 {
            bottomObscured = covered
            updateContentGeometry()
        }
    }

    // MARK: - Layout and zoom

    override func layoutSubviews() {
        super.layoutSubviews()
        // First layout, rotation, Split View, Stage Manager: adapt to the new width (outside this layout pass).
        if bounds.width > 1 && abs(bounds.width - fittedWidth) > 0.5 && !fitScheduled {
            fitScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.fitScheduled = false
                self.adaptToWidth()
            }
        }
        layoutOverlay()
    }

    /// On the first layout, and whenever the user has not zoomed, the page is fitted to the width.
    /// If the user has zoomed, that zoom is kept and the page point in the middle of the screen stays there.
    private func adaptToWidth() {
        guard bounds.width > 1 && bounds.height > 1 else { return }
        let firstTime = fitScale == 0
        let wasFitted = firstTime || abs(zoomScale - fitScale) < fitScale * 0.01
        let oldZoom = max(zoomScale, 0.01)
        let centre = CGPoint(x: (contentOffset.x + bounds.width / 2) / oldZoom,
                             y: (contentOffset.y + bounds.height / 2) / oldZoom)

        fittedWidth = bounds.width
        let fit = bounds.width / PageSize.width
        fitScale = fit
        minimumZoomScale = min(fit, bounds.height / PageSize.height)
        maximumZoomScale = max(fit * 4, 2)
        let target = wasFitted ? fit : min(max(zoomScale, minimumZoomScale), maximumZoomScale)
        if abs(zoomScale - target) > 0.0001 {
            setZoomScale(target, animated: false)
        }
        updateContentGeometry()
        updateObscuredInset()

        if firstTime {
            scrollToTop()
            return
        }
        let z = zoomScale
        let minX = -contentInset.left
        let maxX = max(minX, contentSize.width - bounds.width + contentInset.right)
        let minY = -contentInset.top
        let maxY = max(minY, contentSize.height - bounds.height + contentInset.bottom)
        let x = min(max(centre.x * z - bounds.width / 2, minX), maxX)
        let y = min(max(centre.y * z - bounds.height / 2, minY), maxY)
        setContentOffset(CGPoint(x: x, y: y), animated: false)
    }

    /// Call after every zoom change.
    func updateContentGeometry() {
        let z = zoomScale
        let size = CGSize(width: PageSize.width * z, height: PageSize.height * z)
        if contentSize != size {
            contentSize = size
        }
        // Centre the page horizontally when zoomed out below the screen width.
        let side = max(0, (bounds.width - size.width) / 2)
        let inset = UIEdgeInsets(top: 0, left: side, bottom: bottomObscured, right: side)
        if abs(contentInset.left - inset.left) > 0.5 || abs(contentInset.bottom - inset.bottom) > 0.5 {
            contentInset = inset
        }
        layoutOverlay()
    }

    func layoutOverlay() {
        let z = zoomScale
        let frame = CGRect(x: 0, y: 0, width: PageSize.width * z, height: PageSize.height * z)
        if overlayView.frame != frame {
            overlayView.frame = frame
        }
        if pageFrameView.frame != frame {
            pageFrameView.frame = frame
        }
    }

    func keepOverlayOnTop() {
        layoutOverlay()
        if subviews.last !== overlayView {
            bringSubviewToFront(overlayView)
        }
    }

    func scrollToTop() {
        setContentOffset(CGPoint(x: -contentInset.left, y: -contentInset.top), animated: false)
    }
}

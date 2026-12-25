import AVFoundation
import SwiftUI
import UIKit

/// The camera sends both lenses stacked in one encoded picture. Crop only at display time.
enum LiveLens: String, Hashable {
    case both = "Both"
    case first = "Lens 1"
    case second = "Lens 2"
}

/// iPhone counterpart of the Mac video view: an AVSampleBufferDisplayLayer (hardware decode) with digital zoom.
/// Pinch to zoom (toward the fingers), drag to pan while zoomed, double-tap to reset.
final class VideoLayerView: UIView, UIGestureRecognizerDelegate {
    let displayLayer = AVSampleBufferDisplayLayer()

    private var lens: LiveLens = .both
    private var zoom: CGFloat = 1
    private var pan = CGPoint.zero
    private var pinchZoom: CGFloat = 1
    private var panStart = CGPoint.zero

    /// Reports the current zoom factor (1 = fit) so the UI can show an indicator.
    var onZoomChange: ((CGFloat) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(displayLayer)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.delegate = self
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        doubleTap.numberOfTapsRequired = 2
        [pinch, drag, doubleTap].forEach(addGestureRecognizer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyTransform()
    }

    private func applyTransform() {
        clampPan()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Bounds and position, not frame: frame is distorted by the zoom transform.
        // A single lens is half of the composite frame. The containing view has the
        // aspect ratio of that half; expand the layer to two lens heights and clip it.
        // UIKit's y axis grows downward: move the full frame down to see its top half.
        let cropped = lens != .both
        let fullHeight = bounds.height * (cropped ? 2 : 1)
        let offset: CGFloat = lens == .first ? bounds.height / 2 : (lens == .second ? -bounds.height / 2 : 0)
        displayLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: fullHeight)
        displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY + offset * zoom)
        displayLayer.setAffineTransform(CGAffineTransform(translationX: pan.x, y: pan.y).scaledBy(x: zoom, y: zoom))
        CATransaction.commit()
    }

    private func clampPan() {
        let maxX = max(0, (zoom - 1) * bounds.width / 2)
        let maxY = max(0, (zoom - 1) * bounds.height / 2)
        pan.x = min(max(pan.x, -maxX), maxX)
        pan.y = min(max(pan.y, -maxY), maxY)
    }

    /// Zooms, keeping the picture under `anchor` (view coordinates; nil = centre) where it is.
    func setZoom(_ newValue: CGFloat, anchor: CGPoint? = nil) {
        let clamped = min(max(newValue, 1), 8)
        guard clamped != zoom else { return }
        if let anchor {
            let offset = CGPoint(x: anchor.x - bounds.midX, y: anchor.y - bounds.midY)
            pan = CGPoint(x: offset.x - (offset.x - pan.x) * clamped / zoom,
                          y: offset.y - (offset.y - pan.y) * clamped / zoom)
        }
        zoom = clamped
        if zoom == 1 { pan = .zero }
        applyTransform()
        onZoomChange?(zoom)
    }

    func resetZoom() { pan = .zero; setZoom(1) }

    /// Restore fit on a lens change, retaining the same display layer and decoder.
    func setLens(_ value: LiveLens) {
        guard lens != value else { return }
        lens = value
        zoom = 1
        pan = .zero
        applyTransform()
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        if g.state == .began { pinchZoom = zoom }
        setZoom(pinchZoom * g.scale, anchor: g.location(in: self))
    }

    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        if g.state == .began { panStart = pan }
        let t = g.translation(in: self)
        pan = CGPoint(x: panStart.x + t.x, y: panStart.y + t.y)
        applyTransform()
    }

    @objc private func doubleTapped() {
        if zoom > 1.01 { resetZoom() } else { setZoom(2) }
    }

    // Only pan while zoomed in, so a plain swipe still reaches scroll views and pagers.
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        g is UIPanGestureRecognizer ? zoom > 1.01 : true
    }
}

/// Holds a renderer's video view. A camera's video moves between surfaces (its own view ↔ a grid tile): the
/// surface that appeared last owns it, and a surface being torn down never takes it back from another.
final class VideoHostView: UIView {
    let content: VideoLayerView
    private var lens: LiveLens
    private var onZoom: ((CGFloat) -> Void)?

    init(content: VideoLayerView, lens: LiveLens, onZoom: ((CGFloat) -> Void)?) {
        self.content = content
        self.lens = lens
        self.onZoom = onZoom
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        attach()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { attach() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard content.superview === self, content.frame != bounds else { return }
        content.frame = bounds
    }

    private func attach() {
        guard content.superview !== self else { return }
        content.removeFromSuperview()
        content.frame = bounds
        content.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(content)
        applyPresentation()
    }

    func updatePresentation(lens: LiveLens, onZoom: ((CGFloat) -> Void)?) {
        self.lens = lens
        self.onZoom = onZoom
        applyPresentation()
    }

    private func applyPresentation() {
        // A disappearing SwiftUI host must never change the crop or zoom handler of
        // the view that has already moved to a different screen.
        guard content.superview === self else { return }
        content.onZoomChange = onZoom
        content.setLens(lens)
    }

    func detachIfOwner() {
        if content.superview === self { content.removeFromSuperview() }
    }
}

struct VideoSurface: UIViewRepresentable {
    let renderer: VideoRenderer
    var onZoom: ((CGFloat) -> Void)? = nil
    var lens: LiveLens = .both

    func makeUIView(context: Context) -> VideoHostView {
        VideoHostView(content: renderer.view, lens: lens, onZoom: onZoom)
    }

    func updateUIView(_ view: VideoHostView, context: Context) {
        view.updatePresentation(lens: lens, onZoom: onZoom)
    }

    static func dismantleUIView(_ view: VideoHostView, coordinator: ()) {
        view.detachIfOwner()
    }
}

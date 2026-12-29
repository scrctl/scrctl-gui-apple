#if os(iOS)
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// UIKit-backed touch surface for the remote screen. SwiftUI gestures cannot
/// express touch counts, so the multi-finger vocabulary of Screens lives here:
/// one finger moves the cursor, two fingers scroll or pan a zoomed image,
/// two-finger taps click the right button, three-finger taps the middle one,
/// and a pinch magnifies.
struct RemoteTouchSurface: UIViewRepresentable {
    @Environment(\.scenePhase) private var scenePhase
    var sunshineModel: SessionViewModel? = nil
    var onTap: (CGPoint) -> Void
    var onDrag: (CGPoint) -> Void
    var onDragEnd: () -> Void
    var onRightClick: (CGPoint) -> Void
    var onMiddleClick: () -> Void
    var onToggleChrome: () -> Void
    var onScroll: (CGSize, Bool) -> Void
    var onScrollEnded: () -> Void
    var onDragZoomed: (CGSize) -> Void
    var isZoomed: () -> Bool
    var isCenteredTrackpad: () -> Bool
    var onPinchBegan: (CGPoint) -> Void
    var onPinchChanged: (CGFloat, CGPoint) -> Void
    var onPinchEnded: () -> Void
    var onPressBegan: (PointerButton, CGPoint) -> Void
    var onPressMoved: (CGPoint) -> Void
    var onHeldDragMoved: (CGPoint) -> Void
    var onHeldTransformBegan: (CGPoint) -> Void
    var onHeldTransformChanged: (CGFloat, CGPoint) -> Void
    var onPressEnded: () -> Void
    var onThreeFingerSwipe: (UISwipeGestureRecognizer.Direction) -> Void

    func makeUIView(context: Context) -> TouchGestureView {
        let view = sunshineModel == nil ? TouchGestureView() : SunshineTouchGestureView()
        view.handlers = self
        return view
    }

    func updateUIView(_ uiView: TouchGestureView, context: Context) {
        uiView.handlers = self
        if let sunshine = uiView as? SunshineTouchGestureView {
            sunshine.updateFocus(active: scenePhase == .active)
        }
    }
}

class TouchGestureView: UIView, UIGestureRecognizerDelegate {
    var handlers: RemoteTouchSurface?

    // Reserve three-finger gestures on the remote canvas for remote input.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    private var twoPanTranslation = CGPoint.zero
    private var pinchActive = false
    private var pressActive = false
    private var twoPan: UIPanGestureRecognizer!
    private var pinch: UIPinchGestureRecognizer!
    private var heldTransformDistance: CGFloat?
    private var heldFingerPosition: CGPoint?

    init() {
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        isAccessibilityElement = false

        let singlePan = UIPanGestureRecognizer(target: self, action: #selector(handleSinglePan))
        singlePan.minimumNumberOfTouches = 1
        singlePan.maximumNumberOfTouches = 1
        singlePan.delegate = self
        addGestureRecognizer(singlePan)

        let twoPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoPan))
        twoPan.minimumNumberOfTouches = 2
        twoPan.maximumNumberOfTouches = 2
        twoPan.delegate = self
        addGestureRecognizer(twoPan)
        self.twoPan = twoPan

        let twoTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoTap))
        twoTap.numberOfTouchesRequired = 2
        twoTap.numberOfTapsRequired = 1
        addGestureRecognizer(twoTap)

        let twoDoubleTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoDoubleTap))
        twoDoubleTap.numberOfTouchesRequired = 2
        twoDoubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(twoDoubleTap)
        twoTap.require(toFail: twoDoubleTap)

        let threeTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeTap))
        threeTap.numberOfTouchesRequired = 3
        addGestureRecognizer(threeTap)
        twoDoubleTap.require(toFail: threeTap)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch))
        pinch.delegate = self
        addGestureRecognizer(pinch)
        self.pinch = pinch

        let trackpad = TrackpadTwoFingerGestureRecognizer(target: self, action: #selector(handleTrackpad))
        trackpad.delegate = self
        addGestureRecognizer(trackpad)

        let held = HeldDragGestureRecognizer(target: self, action: #selector(handleHeldDrag))
        addGestureRecognizer(held)
        held.require(toFail: threeTap)

        let heldRight = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress))
        heldRight.numberOfTouchesRequired = 2
        heldRight.allowableMovement = 12
        heldRight.minimumPressDuration = 0.45
        addGestureRecognizer(heldRight)
        twoTap.require(toFail: heldRight)

        let heldMiddle = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress))
        heldMiddle.numberOfTouchesRequired = 3
        heldMiddle.allowableMovement = 12
        heldMiddle.minimumPressDuration = 0.45
        addGestureRecognizer(heldMiddle)
        threeTap.require(toFail: heldMiddle)

        for direction: UISwipeGestureRecognizer.Direction in [.up, .down, .left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(handleThreeFingerSwipe))
            swipe.numberOfTouchesRequired = 3
            swipe.direction = direction
            addGestureRecognizer(swipe)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("TouchGestureView is only created programmatically")
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let centered = handlers?.isCenteredTrackpad() == true
        if gestureRecognizer is TrackpadTwoFingerGestureRecognizer {
            return centered
        }
        if gestureRecognizer === twoPan || gestureRecognizer === pinch {
            return !centered
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // A pinch and a two-finger drag start with the same touches; the pinch
        // wins while it is active, then dragging resumes on the next gesture.
        let pair: [UIGestureRecognizer] = [gestureRecognizer, otherGestureRecognizer]
        return pair.contains { $0 === pinch } && pair.contains { $0 === twoPan }
    }

    @objc private func handleSinglePan(_ gesture: UIPanGestureRecognizer) {
        let location = gesture.location(in: self)
        switch gesture.state {
        case .began, .changed:
            guard !pressActive else { return }
            let translation = gesture.translation(in: self)
            if (translation.x * translation.x + translation.y * translation.y).squareRoot() > 3 {
                handlers?.onDrag(location)
            }
        case .ended, .cancelled, .failed:
            if !pressActive {
                handlers?.onDragEnd()
            }
        default:
            break
        }
    }

    private var firstScroll = true

    @objc private func handleTwoPan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        switch gesture.state {
        case .began:
            firstScroll = true
            twoPanTranslation = .zero
        case .changed:
            guard !pinchActive, !pressActive else {
                twoPanTranslation = translation
                return
            }
            let delta = CGSize(
                width: translation.x - twoPanTranslation.x,
                height: translation.y - twoPanTranslation.y
            )
            twoPanTranslation = translation
            if handlers?.isZoomed() == true {
                handlers?.onDragZoomed(delta)
            } else {
                handlers?.onScroll(CGSize(width: -delta.width, height: -delta.height), firstScroll)
                firstScroll = false
            }
        case .ended, .cancelled, .failed:
            handlers?.onScrollEnded()
            twoPanTranslation = .zero
        default:
            break
        }
    }

    @objc private func handleTrackpad(_ gesture: TrackpadTwoFingerGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            guard !pressActive else { return }
            switch gesture.mode {
            case .scroll:
                handlers?.onScroll(CGSize(width: -gesture.delta.x, height: -gesture.delta.y), gesture.state == .began)
            case .pinch:
                if gesture.state == .began {
                    handlers?.onPinchBegan(gesture.startCenter)
                }
                handlers?.onPinchChanged(gesture.scale, gesture.center)
            case nil:
                break
            }
        case .ended, .cancelled, .failed:
            handlers?.onScrollEnded()
            if gesture.mode == .pinch {
                handlers?.onPinchEnded()
            }
        default:
            break
        }
    }

    @objc private func handleTwoTap(_ gesture: UITapGestureRecognizer) {
        handlers?.onRightClick(gesture.location(in: self))
    }

    @objc private func handleTwoDoubleTap(_ gesture: UITapGestureRecognizer) {
        handlers?.onToggleChrome()
    }

    @objc private func handleThreeTap(_ gesture: UITapGestureRecognizer) {
        handlers?.onMiddleClick()
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        let focal = gesture.location(in: self)
        switch gesture.state {
        case .began:
            pinchActive = true
            handlers?.onPinchBegan(focal)
        case .changed:
            guard !pressActive else { return }
            pinchActive = true
            handlers?.onPinchChanged(gesture.scale, focal)
        case .ended, .cancelled, .failed:
            pinchActive = false
            handlers?.onPinchEnded()
        default:
            break
        }
    }

    @objc private func handleHeldDrag(_ gesture: HeldDragGestureRecognizer) {
        if gesture.state == .ended, let tap = gesture.tapPosition {
            handlers?.onTap(tap)
            return
        }
        switch gesture.state {
        case .began:
            guard let point = gesture.points.first else { return }
            pressActive = true
            heldFingerPosition = point
            handlers?.onPressBegan(.left, gesture.priorTapPosition ?? point)
        case .changed:
            let points = gesture.points
            if points.count >= 2 {
                heldFingerPosition = nil
                guard points.count == 2 else { return }
                let focal = CGPoint(x: (points[0].x + points[1].x) / 2, y: (points[0].y + points[1].y) / 2)
                let distance = max(hypot(points[0].x - points[1].x, points[0].y - points[1].y), 1)
                if let start = heldTransformDistance, !gesture.touchSetChanged {
                    handlers?.onHeldTransformChanged(distance / start, focal)
                } else {
                    heldTransformDistance = distance
                    handlers?.onHeldTransformBegan(focal)
                }
            } else {
                if heldTransformDistance != nil {
                    heldTransformDistance = nil
                    handlers?.onPinchEnded()
                }
                if let point = points.first, let last = heldFingerPosition,
                   !gesture.touchSetChanged, last != point {
                    handlers?.onHeldDragMoved(
                        CGPoint(x: point.x - last.x, y: point.y - last.y)
                    )
                }
                heldFingerPosition = points.first
            }
        case .ended, .cancelled:
            pressActive = false
            heldFingerPosition = nil
            if heldTransformDistance != nil {
                heldTransformDistance = nil
                handlers?.onPinchEnded()
            }
            handlers?.onPressEnded()
        default:
            break
        }
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        let button: PointerButton = switch gesture.numberOfTouchesRequired {
        case 1: .left
        case 2: .right
        default: .middle
        }
        let location = gesture.location(in: self)
        switch gesture.state {
        case .began:
            pressActive = true
            handlers?.onPressBegan(button, location)
        case .changed:
            handlers?.onPressMoved(location)
        case .ended, .cancelled, .failed:
            pressActive = false
            handlers?.onPressEnded()
        default:
            break
        }
    }

    @objc private func handleThreeFingerSwipe(_ gesture: UISwipeGestureRecognizer) {
        handlers?.onThreeFingerSwipe(gesture.direction)
    }
}
/// Chooses one two-finger action and keeps it for the lifetime of that touch pair.
final class TrackpadTwoFingerGestureRecognizer: UIGestureRecognizer {
    private var fingers: Set<UITouch> = []
    private var startDistance: CGFloat = 1
    private(set) var mode: TrackpadTwoFingerMode?
    private(set) var startCenter = CGPoint.zero
    private(set) var center = CGPoint.zero
    private(set) var delta = CGPoint.zero
    private(set) var scale: CGFloat = 1

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        fingers.formUnion(touches)
        if fingers.count > 2 {
            finish(cancelled: true)
        } else if let pair = currentPair() {
            startCenter = pair.center
            center = pair.center
            startDistance = max(pair.distance, 1)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let pair = currentPair() else { return }
        if mode == nil {
            mode = TrackpadTwoFingerMode.recognize(
                translation: hypot(pair.center.x - startCenter.x, pair.center.y - startCenter.y),
                spanChange: abs(pair.distance - startDistance)
            )
            guard mode != nil else { return }
        }
        delta = CGPoint(x: pair.center.x - center.x, y: pair.center.y - center.y)
        center = pair.center
        scale = pair.distance / startDistance
        state = state == .possible ? .began : .changed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(cancelled: true)
    }

    override func reset() {
        fingers.removeAll()
        mode = nil
        super.reset()
    }

    private func currentPair() -> (center: CGPoint, distance: CGFloat)? {
        guard fingers.count == 2 else { return nil }
        var iterator = fingers.makeIterator()
        guard let first = iterator.next()?.location(in: view),
              let second = iterator.next()?.location(in: view) else { return nil }
        return (
            CGPoint(x: (first.x + second.x) / 2, y: (first.y + second.y) / 2),
            hypot(first.x - second.x, first.y - second.y)
        )
    }

    private func finish(cancelled: Bool) {
        if state == .began || state == .changed {
            state = cancelled ? .cancelled : .ended
        } else {
            state = .failed
        }
    }
}

/// Recognizes a single-finger hold, then keeps the gesture active across
/// touch-count changes so the user can navigate without dropping the drag.
final class HeldDragGestureRecognizer: UIGestureRecognizer {
    private var fingers: [UITouch] = []
    private var holdFinger: UITouch?
    private var initialPosition = CGPoint.zero
    private var initialTime: TimeInterval = 0
    private var timer: Timer?
    private var lastTap: (position: CGPoint, time: TimeInterval)?
    private(set) var touchSetChanged = false
    private(set) var priorTapPosition: CGPoint?
    private(set) var tapPosition: CGPoint?

    var points: [CGPoint] {
        let controls = fingers.count == 1 ? fingers : fingers.filter { $0 !== holdFinger }
        return controls.map { $0.location(in: view) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        fingers.append(contentsOf: touches)
        if state == .began || state == .changed {
            touchSetChanged = true
            state = .changed
        } else if fingers.count == 1, let touch = fingers.first {
            let point = touch.location(in: view)
            initialPosition = point
            initialTime = touch.timestamp
            let priorTap = lastTap
            lastTap = nil
            if let priorTap,
               (0...0.3).contains(initialTime - priorTap.time),
               hypot(point.x - priorTap.position.x, point.y - priorTap.position.y) <= 40 {
                priorTapPosition = priorTap.position
                recognizeHold()
                return
            }
            let timer = Timer(timeInterval: 0.45, target: self, selector: #selector(recognizeHold), userInfo: nil, repeats: false)
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else {
            lastTap = nil
            state = .failed
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .began || state == .changed {
            guard fingers.count == 1 || touches.contains(where: { $0 !== holdFinger }) else { return }
            touchSetChanged = false
            state = .changed
        } else if let point = points.first,
                  hypot(point.x - initialPosition.x, point.y - initialPosition.y) > 12 {
            state = .failed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible {
            guard fingers.count == 1, let touch = fingers.first, touches.contains(touch),
                  touch.timestamp - initialTime < 0.45 else {
                state = .failed
                return
            }
            tapPosition = initialPosition
            lastTap = (initialPosition, touch.timestamp)
            state = .recognized
            return
        }
        fingers.removeAll { touches.contains($0) }
        if let holdFinger, touches.contains(holdFinger) { self.holdFinger = fingers.first }
        guard state == .began || state == .changed else { return }
        touchSetChanged = true
        state = fingers.isEmpty ? .ended : .changed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = state == .began || state == .changed ? .cancelled : .failed
    }

    override func reset() {
        timer?.invalidate()
        timer = nil
        fingers.removeAll()
        holdFinger = nil
        priorTapPosition = nil
        tapPosition = nil
        touchSetChanged = false
        super.reset()
    }

    @objc private func recognizeHold() {
        guard state == .possible, fingers.count == 1 else { return }
        holdFinger = fingers.first
        state = .began
    }
}
#endif

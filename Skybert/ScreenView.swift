import AVFoundation
import GameController
import SkybertKit
import SkybertViewer
import SwiftUI
import UIKit

/// The remote screen with touch, mouse and keyboard input.
struct ScreenView: UIViewControllerRepresentable {
    let session: RemoteSession
    @Binding var showsKeyboard: Bool

    func makeUIViewController(context: Context) -> ScreenController {
        let controller = ScreenController(session: session)
        controller.keyboard.onDismiss = { showsKeyboard = false }
        return controller
    }

    func updateUIViewController(_ controller: ScreenController, context: Context) {
        // Reading these here makes SwiftUI call again when they change.
        controller.show(session.viewport, cursor: session.cursor)
        controller.setKeyboard(shown: showsKeyboard)
    }
}

final class ScreenController: UIViewController, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    private let session: RemoteSession
    let keyboard = KeyboardCatcher()
    private let cursorView = UIImageView()
    private var observers: [NSObjectProtocol] = []
    private var lastTap = (time: 0.0, count: 0)
    private var cursorShape: CursorShape?

    init(session: RemoteSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var prefersPointerLocked: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.clipsToBounds = true
        view.isMultipleTouchEnabled = true
        view.layer.addSublayer(session.layer)
        cursorView.layer.zPosition = 1
        view.addSubview(cursorView)
        keyboard.session = session
        view.addSubview(keyboard)
        view.addInteraction(UIPointerInteraction(delegate: self))
        addGestures()
        observeDevices()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        session.viewport.setView(width: view.bounds.width, height: view.bounds.height)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        for mouse in GCMouse.mice() { disconnect(mouse) }
        GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = nil
    }

    func show(_ viewport: Viewport, cursor: CursorShape?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let scale = viewport.scale
        session.layer.frame = CGRect(
            x: viewport.originX, y: viewport.originY, width: viewport.remoteWidth * scale,
            height: viewport.remoteHeight * scale)
        let point = viewport.viewPoint(x: viewport.pointerX, y: viewport.pointerY)
        if let cursor, cursor != cursorShape, let image = UIImage(data: cursor.png) {
            cursorShape = cursor
            cursorView.image = image
        }
        if let shape = cursorShape {
            // Never smaller than on the Mac: a fitted display would make it a speck.
            let size = max(scale, 0.8)
            cursorView.frame = CGRect(
                x: point.x - shape.hotspotX * size, y: point.y - shape.hotspotY * size, width: shape.width * size,
                height: shape.height * size)
        } else {
            let arrow = UIImage(systemName: "cursorarrow")
            if cursorView.image == nil {
                cursorView.image = arrow
                cursorView.tintColor = .white
            }
            cursorView.frame = CGRect(x: point.x, y: point.y, width: 16, height: 22)
        }
        CATransaction.commit()
    }

    func setKeyboard(shown: Bool) {
        if shown != keyboard.isFirstResponder {
            _ = shown ? keyboard.becomeFirstResponder() : keyboard.resignFirstResponder()
        }
    }

    // MARK: Touch

    private func addGestures() {
        // Fingers only: a mouse arrives through GCMouse.
        let fingers = [UITouch.TouchType.direct.rawValue as NSNumber]
        func add<G: UIGestureRecognizer>(_ gesture: G, _ configure: (G) -> Void = { _ in }) -> G {
            gesture.allowedTouchTypes = fingers
            gesture.delegate = self
            configure(gesture)
            view.addGestureRecognizer(gesture)
            return gesture
        }
        let drag = add(UILongPressGestureRecognizer(target: self, action: #selector(drag))) {
            // Tap, then touch again and move: drags with the button held.
            $0.numberOfTapsRequired = 1
            $0.minimumPressDuration = 0.12
            $0.allowableMovement = 1000
        }
        _ = add(UIPanGestureRecognizer(target: self, action: #selector(movePointer))) {
            $0.maximumNumberOfTouches = 1
            $0.require(toFail: drag)
        }
        _ = add(UITapGestureRecognizer(target: self, action: #selector(tap)))
        _ = add(UITapGestureRecognizer(target: self, action: #selector(rightClick))) { $0.numberOfTouchesRequired = 2 }
        _ = add(UIPanGestureRecognizer(target: self, action: #selector(scroll))) {
            $0.minimumNumberOfTouches = 2
            $0.maximumNumberOfTouches = 2
        }
        _ = add(UIPinchGestureRecognizer(target: self, action: #selector(pinch)))
        _ = add(UIPanGestureRecognizer(target: self, action: #selector(panPicture))) {
            $0.minimumNumberOfTouches = 3
            $0.maximumNumberOfTouches = 3
        }
    }

    func gestureRecognizer(
        _ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { false }

    @objc private func movePointer(_ gesture: UIPanGestureRecognizer) {
        let distance = gesture.translation(in: view)
        gesture.setTranslation(.zero, in: view)
        // Slow is precise, fast crosses the screen.
        let speed = hypot(gesture.velocity(in: view).x, gesture.velocity(in: view).y)
        let gain = 1 + min(speed / 800, 2)
        session.movePointer(dx: distance.x * gain, dy: distance.y * gain)
    }

    @objc private func tap(_ gesture: UITapGestureRecognizer) {
        let now = MonotonicClock.now
        lastTap = (now, now - lastTap.time < 0.4 ? min(lastTap.count + 1, 3) : 1)
        session.click(.left, clicks: lastTap.count)
    }

    @objc private func rightClick(_ gesture: UITapGestureRecognizer) { session.click(.right) }

    private var dragPoint = CGPoint.zero

    @objc private func drag(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: view)
        switch gesture.state {
        case .began:
            dragPoint = point
            session.button(.left, down: true)
        case .changed:
            session.movePointer(dx: point.x - dragPoint.x, dy: point.y - dragPoint.y)
            dragPoint = point
        case .ended, .cancelled, .failed: session.button(.left, down: false)
        default: break
        }
    }

    @objc private func scroll(_ gesture: UIPanGestureRecognizer) {
        let distance = gesture.translation(in: view)
        gesture.setTranslation(.zero, in: view)
        session.scroll(dx: distance.x, dy: distance.y)
    }

    @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
        let point = gesture.location(in: view)
        session.viewport.pinch(by: gesture.scale, x: point.x, y: point.y)
        gesture.scale = 1
    }

    @objc private func panPicture(_ gesture: UIPanGestureRecognizer) {
        let distance = gesture.translation(in: view)
        gesture.setTranslation(.zero, in: view)
        session.viewport.pan(dx: distance.x, dy: distance.y)
    }

    // MARK: Hardware mouse and keyboard

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        .hidden()  // The Mac's pointer is drawn instead.
    }

    private func observeDevices() {
        func observe(_ name: Notification.Name, _ body: @escaping @MainActor () -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated(body)
            })
        }
        observe(.GCMouseDidConnect) { [weak self] in self?.connectDevices() }
        observe(.GCKeyboardDidConnect) { [weak self] in self?.connectDevices() }
        connectDevices()
    }

    // GameController calls these on the main queue unless told otherwise.
    private func connectDevices() {
        for mouse in GCMouse.mice() {
            guard let input = mouse.mouseInput else { continue }
            input.mouseMovedHandler = { [weak session] _, dx, dy in
                // Up is positive there.
                MainActor.assumeIsolated { session?.movePointer(dx: Double(dx), dy: Double(-dy)) }
            }
            input.scroll.valueChangedHandler = { [weak session] _, x, y in
                MainActor.assumeIsolated { session?.scroll(dx: Double(x), dy: Double(y)) }
            }
            connect(input.leftButton, to: .left)
            if let right = input.rightButton { connect(right, to: .right) }
            if let middle = input.middleButton { connect(middle, to: .middle) }
        }
        GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = { [weak session] _, _, key, down in
            let usage = UInt16(clamping: key.rawValue)
            MainActor.assumeIsolated { session?.key(usage, down: down) }
        }
    }

    private func connect(_ input: GCControllerButtonInput, to button: PointerButton) {
        input.pressedChangedHandler = { [weak self] _, _, down in
            MainActor.assumeIsolated {
                guard let self else { return }
                if down {
                    let now = MonotonicClock.now
                    self.lastTap = (now, now - self.lastTap.time < 0.4 ? min(self.lastTap.count + 1, 3) : 1)
                }
                self.session.button(button, down: down, clicks: self.lastTap.count)
            }
        }
    }

    private func disconnect(_ mouse: GCMouse) {
        guard let input = mouse.mouseInput else { return }
        input.mouseMovedHandler = nil
        input.scroll.valueChangedHandler = nil
        for button in [input.leftButton, input.rightButton, input.middleButton] { button?.pressedChangedHandler = nil }
    }
}

/// Invisible; brings up the on-screen keyboard and passes on what is typed.
final class KeyboardCatcher: UIView, UIKeyInput {
    weak var session: RemoteSession?
    var onDismiss: () -> Void = {}

    // The Mac corrects and capitalizes, or doesn't, by its own settings.
    var autocorrectionType = UITextAutocorrectionType.no
    var autocapitalizationType = UITextAutocapitalizationType.none
    var spellCheckingType = UITextSpellCheckingType.no
    var smartQuotesType = UITextSmartQuotesType.no
    var smartDashesType = UITextSmartDashesType.no
    var smartInsertDeleteType = UITextSmartInsertDeleteType.no

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }

    // A hardware keyboard also types here, but its keys already went through GCKeyboard.
    private var hardware: Bool { GCKeyboard.coalesced != nil }

    func insertText(_ text: String) {
        guard !hardware else { return }
        if text == "\n" { session?.press(KeyMap.returnKey) } else { session?.type(text) }
    }

    func deleteBackward() {
        if !hardware { session?.press(KeyMap.delete) }
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        // The user can also close it from the keyboard itself.
        if resigned { DispatchQueue.main.async { self.onDismiss() } }
        return resigned
    }
}

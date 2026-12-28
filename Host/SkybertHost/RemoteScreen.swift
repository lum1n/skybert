import AVFoundation
import AppKit
import Carbon.HIToolbox
import SkybertKit
import SkybertViewer
import SwiftUI

/// The remote screen with this Mac's mouse, trackpad and keyboard.
struct RemoteScreen: NSViewRepresentable {
    let session: RemoteSession

    func makeNSView(context: Context) -> RemoteScreenView { RemoteScreenView(session: session) }

    func updateNSView(_ view: RemoteScreenView, context: Context) {
        // Reading these here makes SwiftUI call again when they change.
        view.show(session.viewport, cursor: session.cursor)
    }

    static func dismantleNSView(_ view: RemoteScreenView, coordinator: ()) { view.disconnect() }
}

final class RemoteScreenView: NSView {
    private let session: RemoteSession
    private let video: VideoView
    private var held = HeldInputs()
    private var monitor: Any?
    private var observers: [any NSObjectProtocol] = []
    /// The remote pointer's shape is this Mac's pointer over the picture, so it moves without delay.
    private var cursor = NSCursor.arrow
    private var cursorKey: (shape: CursorShape, scale: Double)?

    init(session: RemoteSession) {
        self.session = session
        video = VideoView(layer: session.layer)
        super.init(frame: .zero)
        clipsToBounds = true
        addSubview(video)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// From the top left, like the remote's coordinates.
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func show(_ viewport: Viewport, cursor shape: CursorShape?) {
        let scale = viewport.scale
        let frame = CGRect(
            x: viewport.originX, y: viewport.originY, width: viewport.remoteWidth * scale,
            height: viewport.remoteHeight * scale)
        if video.frame != frame {
            video.frame = frame
            window?.invalidateCursorRects(for: self)
        }
        // Never smaller than on the remote: a fitted display would make it a speck.
        let size = max(scale, 0.8)
        if let shape, cursorKey?.shape != shape || cursorKey?.scale != size, let image = NSImage(data: shape.png) {
            image.size = CGSize(width: shape.width * size, height: shape.height * size)
            cursor = NSCursor(image: image, hotSpot: CGPoint(x: shape.hotspotX * size, y: shape.hotspotY * size))
            cursorKey = (shape, size)
            window?.invalidateCursorRects(for: self)
        }
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        // Not now: SwiftUI may be laying out, when its state mustn't change.
        DispatchQueue.main.async { [self] in session.viewport.setView(width: bounds.width, height: bounds.height) }
    }

    override func resetCursorRects() { addCursorRect(video.frame.intersection(bounds), cursor: cursor) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        disconnect()
        guard let window else { return }
        // Reopening it with the app would connect without anyone asking.
        window.isRestorable = false
        window.makeFirstResponder(self)
        // Ahead of the menus, so that shortcuts reach the remote, and because a view isn't told of
        // keys released while Command is down.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, self.handleKey(event) else { return event }
            return nil
        }
        func observe(_ name: Notification.Name, _ body: @escaping @MainActor () -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { _ in
                MainActor.assumeIsolated(body)
            })
        }
        observe(NSWindow.didBecomeKeyNotification) { [weak self] in self?.session.shareClipboard() }
        // Whatever is released from now on happens elsewhere.
        observe(NSWindow.didResignKeyNotification) { [weak self] in self?.releaseAll() }
    }

    func disconnect() {
        releaseAll()
        monitor.map(NSEvent.removeMonitor)
        monitor = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    private func send(_ event: InputEvent) {
        held.note(event)
        session.send(event)
    }

    private func releaseAll() { for event in held.releaseAll() { session.send(event) } }

    // MARK: Keyboard

    private func handleKey(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.isKeyWindow, window.firstResponder === self else { return false }
        let iso = KBGetLayoutType(Int16(LMGetKbdType())) == kKeyboardISO
        // Such as Fn, which means nothing elsewhere.
        guard let usage = KeyMap.usage(forVirtualKey: event.keyCode, iso: iso) else { return false }
        switch event.type {
        case .flagsChanged where usage == KeyMap.capsLock:
            // One event each time it switches; the remote switches on every press.
            send(.key(usage: usage, down: true))
            send(.key(usage: usage, down: false))
        case .flagsChanged:
            for change in held.modifierChanged(usage, isActive: isActive(usage, in: event.modifierFlags)) {
                session.send(change)
            }
        // The remote repeats held keys by its own settings.
        case .keyDown: if !event.isARepeat { send(.key(usage: usage, down: true)) }
        default: if held.keys.contains(usage) { send(.key(usage: usage, down: false)) }
        }
        return true
    }

    private func isActive(_ usage: UInt16, in flags: NSEvent.ModifierFlags) -> Bool {
        switch KeyMap.modifier(for: usage) {
        case .control: flags.contains(.control)
        case .shift: flags.contains(.shift)
        case .option: flags.contains(.option)
        case .command: flags.contains(.command)
        case nil: false
        }
    }

    // MARK: Mouse and trackpad

    private func point(_ event: NSEvent) {
        let place = convert(event.locationInWindow, from: nil)
        session.point(x: place.x, y: place.y)
    }

    private func press(_ button: PointerButton, _ event: NSEvent) {
        window?.makeFirstResponder(self)
        point(event)
        send(.button(button, down: true, clicks: event.clickCount))
    }

    private func release(_ button: PointerButton, _ event: NSEvent) {
        guard held.buttons.contains(button) else { return }
        point(event)
        send(.button(button, down: false, clicks: event.clickCount))
    }

    override func mouseMoved(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { point(event) } }
    override func mouseDragged(with event: NSEvent) { point(event) }
    override func rightMouseDragged(with event: NSEvent) { point(event) }
    override func otherMouseDragged(with event: NSEvent) { point(event) }
    override func mouseDown(with event: NSEvent) { press(.left, event) }
    override func mouseUp(with event: NSEvent) { release(.left, event) }
    override func rightMouseDown(with event: NSEvent) { press(.right, event) }
    override func rightMouseUp(with event: NSEvent) { release(.right, event) }
    override func otherMouseDown(with event: NSEvent) { if event.buttonNumber == 2 { press(.middle, event) } }
    override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { release(.middle, event) } }

    override func scrollWheel(with event: NSEvent) {
        // A wheel counts lines, a trackpad points.
        let unit = event.hasPreciseScrollingDeltas ? 1.0 : 16.0
        session.scroll(dx: event.scrollingDeltaX * unit, dy: event.scrollingDeltaY * unit)
    }

    override func magnify(with event: NSEvent) {
        let place = convert(event.locationInWindow, from: nil)
        session.viewport.pinch(by: 1 + event.magnification, x: place.x, y: place.y)
    }
}

/// Holds the layer that decodes and shows the video.
private final class VideoView: NSView {
    private let video: CALayer

    init(layer: CALayer) {
        video = layer
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func makeBackingLayer() -> CALayer { video }
    /// Clicks are for the view around it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

import AppKit
import SkybertKit

/// Polls what macOS doesn't announce (the pointer, its shape, the clipboard) while clients watch.
@MainActor
final class ScreenWatcher {
    private var clients: [UUID: AsyncStream<HostEvent>.Continuation] = [:]
    private var timer: Timer?
    private var ticks = 0
    private var position = CGPoint(x: CGFloat.nan, y: 0)
    private var shape: CursorShape?
    private var clipboardChange = NSPasteboard.general.changeCount
    private var screenObserver: NSObjectProtocol?
    private let lastMove: () -> Double
    private let sharesClipboard: Bool

    static let clipboardLimit = 1 << 20

    init(sharesClipboard: Bool, lastMove: @escaping () -> Double) {
        self.sharesClipboard = sharesClipboard
        self.lastMove = lastMove
    }

    func add(_ client: AsyncStream<HostEvent>.Continuation) {
        let id = UUID()
        clients[id] = client
        client.onTermination = { _ in Task { @MainActor in self.remove(id) } }
        position.x = .nan
        shape = nil
        if timer == nil { start() }
    }

    func broadcast(_ event: HostEvent) { for client in clients.values { client.yield(event) } }

    /// Text from a client; not sent back to it.
    func setClipboard(_ text: String) {
        guard sharesClipboard, text.utf8.count <= Self.clipboardLimit else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        clipboardChange = NSPasteboard.general.changeCount
    }

    private func remove(_ id: UUID) {
        clients[id] = nil
        guard clients.isEmpty else { return }
        timer?.invalidate()
        timer = nil
        screenObserver.map(NotificationCenter.default.removeObserver)
        screenObserver = nil
    }

    private func start() {
        // What was copied before anyone connected stays here.
        clipboardChange = NSPasteboard.general.changeCount
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { _ in MainActor.assumeIsolated { self.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { self.broadcast(.displaysChanged) } }
    }

    private func tick() {
        ticks += 1
        pollPosition()
        if ticks % 4 == 0 { pollShape() }
        if ticks % 30 == 0, sharesClipboard { pollClipboard() }
    }

    private func pollPosition() {
        // The client already shows its own movement; an echo would pull the pointer back.
        guard MonotonicClock.now - lastMove() > 0.3, let now = CGEvent(source: nil)?.location, now != position else { return }
        position = now
        var display = CGDirectDisplayID()
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(now, 1, &display, &count) == .success, count > 0 else { return }
        let bounds = CGDisplayBounds(display)
        broadcast(.cursor(display: display, x: now.x - bounds.minX, y: now.y - bounds.minY))
    }

    private func pollShape() {
        guard let cursor = NSCursor.currentSystem else { return }
        let image = cursor.image
        // The sharpest representation, for zoomed views.
        let bitmap = image.representations.compactMap { $0 as? NSBitmapImageRep }.max { $0.pixelsWide < $1.pixelsWide }
            ?? image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))
        guard let png = bitmap?.representation(using: .png, properties: [:]), png.count < 512 * 1024 else { return }
        let new = CursorShape(
            png: png, width: image.size.width, height: image.size.height, hotspotX: cursor.hotSpot.x,
            hotspotY: cursor.hotSpot.y)
        guard new != shape else { return }
        shape = new
        broadcast(.cursorShape(new))
    }

    private func pollClipboard() {
        let board = NSPasteboard.general
        guard board.changeCount != clipboardChange else { return }
        clipboardChange = board.changeCount
        // Password managers mark what shouldn't be passed on (nspasteboard.org).
        let secret = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"]
        guard board.types?.contains(where: { secret.contains($0.rawValue) }) != true,
              let text = board.string(forType: .string), text.utf8.count <= Self.clipboardLimit
        else { return }
        broadcast(.clipboard(text))
    }
}

/// Where the remote display sits in the client's view: fitted, zoomed, and following the pointer.
public struct Viewport: Sendable, Equatable {
    public static let maxZoom = 6.0

    /// Remote display size in points.
    public private(set) var remoteWidth = 1.0
    public private(set) var remoteHeight = 1.0
    public private(set) var viewWidth = 1.0
    public private(set) var viewHeight = 1.0
    public private(set) var zoom = 1.0
    /// The remote pointer, in remote points.
    public private(set) var pointerX = 0.0
    public private(set) var pointerY = 0.0
    /// The view position of the remote display's top left corner.
    public private(set) var originX = 0.0
    public private(set) var originY = 0.0

    public init() {}

    /// View points per remote point.
    public var scale: Double { min(viewWidth / remoteWidth, viewHeight / remoteHeight) * zoom }

    public mutating func setView(width: Double, height: Double) {
        guard width > 0, height > 0, width != viewWidth || height != viewHeight else { return }
        viewWidth = width
        viewHeight = height
        clampOrigin()
        reveal()
    }

    public mutating func setRemote(width: Double, height: Double) {
        guard width > 0, height > 0, width != remoteWidth || height != remoteHeight else { return }
        remoteWidth = width
        remoteHeight = height
        zoom = 1
        setPointer(x: width / 2, y: height / 2)
        clampOrigin()
    }

    /// Zooms by `factor`, keeping the remote point under (x, y) in place.
    public mutating func pinch(by factor: Double, x: Double, y: Double) {
        let before = remotePoint(x: x, y: y)
        zoom = min(max(zoom * factor, 1), Self.maxZoom)
        originX = x - before.x * scale
        originY = y - before.y * scale
        clampOrigin()
    }

    /// Moves the picture under two fingers.
    public mutating func pan(dx: Double, dy: Double) {
        originX += dx
        originY += dy
        clampOrigin()
    }

    /// Moves the pointer by a distance in view points, scrolling a zoomed picture to keep it visible.
    public mutating func movePointer(dx: Double, dy: Double) {
        setPointer(x: pointerX + dx / scale, y: pointerY + dy / scale)
    }

    public mutating func setPointer(x: Double, y: Double) {
        pointerX = min(max(x, 0), remoteWidth - 1)
        pointerY = min(max(y, 0), remoteHeight - 1)
        reveal()
    }

    /// Puts the pointer under a view position, as a mouse does. Near the edge of a zoomed picture
    /// this scrolls it, and the pointer stays under the mouse.
    public mutating func point(x: Double, y: Double) {
        let target = remotePoint(x: x, y: y)
        setPointer(x: target.x, y: target.y)
        let moved = remotePoint(x: x, y: y)
        pointerX = min(max(moved.x, 0), remoteWidth - 1)
        pointerY = min(max(moved.y, 0), remoteHeight - 1)
    }

    public func viewPoint(x: Double, y: Double) -> (x: Double, y: Double) {
        (originX + x * scale, originY + y * scale)
    }

    public func remotePoint(x: Double, y: Double) -> (x: Double, y: Double) {
        ((x - originX) / scale, (y - originY) / scale)
    }

    private mutating func reveal() {
        let point = viewPoint(x: pointerX, y: pointerY)
        let marginX = min(48, viewWidth / 4), marginY = min(48, viewHeight / 4)
        if point.x < marginX { originX += marginX - point.x }
        if point.x > viewWidth - marginX { originX -= point.x - (viewWidth - marginX) }
        if point.y < marginY { originY += marginY - point.y }
        if point.y > viewHeight - marginY { originY -= point.y - (viewHeight - marginY) }
        clampOrigin()
    }

    /// No gap at the edges; centred where the picture is smaller than the view.
    private mutating func clampOrigin() {
        let width = remoteWidth * scale, height = remoteHeight * scale
        originX = width <= viewWidth ? (viewWidth - width) / 2 : min(max(originX, viewWidth - width), 0)
        originY = height <= viewHeight ? (viewHeight - height) / 2 : min(max(originY, viewHeight - height), 0)
    }
}

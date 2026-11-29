import AppKit

// Non-activating panel: takes typing without activating Ghostbar, so a fullscreen app
// stays frontmost and its Space doesn't switch. With `interactive` off it is a
// click-through overlay that never takes focus or mouse events.
class OverlayPanel: NSPanel {
    private var dragging = false
    private let headerHeight: CGFloat = 38

    var interactive = true {
        didSet {
            ignoresMouseEvents = !interactive
            if !interactive && isKeyWindow {
                // Re-ordering a window that can't become key hands keyboard focus back to the active app.
                orderOut(nil)
                orderFrontRegardless()
            }
        }
    }

    override var canBecomeKey: Bool { interactive }
    override var canBecomeMain: Bool { false }

    // Ghostbar is not the active app while the panel is key, so the Edit menu may never
    // see these shortcuts; send them straight down the responder chain instead.
    private static let editActions: [String: Selector] = [
        "x": #selector(NSText.cut(_:)),
        "c": #selector(NSText.copy(_:)),
        "v": #selector(NSText.paste(_:)),
        "a": #selector(NSText.selectAll(_:)),
        "z": Selector(("undo:")),
    ]

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods == .command, let key = event.charactersIgnoringModifiers?.lowercased(),
           let action = Self.editActions[key], NSApp.sendAction(action, to: nil, from: self) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        let h = contentView?.frame.height ?? frame.height
        let inHeader = event.locationInWindow.y >= h - headerHeight
        switch event.type {
        case .leftMouseDown:
            dragging = inHeader
        case .leftMouseUp:
            dragging = false
        case .leftMouseDragged where dragging:
            let o = frame.origin
            setFrameOrigin(NSPoint(x: o.x + event.deltaX, y: o.y - event.deltaY))
            return
        default: break
        }
        super.sendEvent(event)
    }
}

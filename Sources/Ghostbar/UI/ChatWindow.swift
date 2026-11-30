import AppKit
import WebKit

class ChatWindow: NSObject, NSWindowDelegate {
    let window: OverlayPanel
    let webView: WKWebViewWrapper
    private let background: NSVisualEffectView

    static let opacityRange: ClosedRange<CGFloat> = 0.2...1

    override init() {
        let savedStr = UserDefaults.standard.string(forKey: "windowFrame")
        let defaultFrame = NSRect(x: 0, y: 0, width: 600, height: 620)
        var initialFrame = defaultFrame
        var shouldCenter = true
        if let s = savedStr {
            let f = NSRectFromString(s)
            if f.width > 100 && f.height > 100 { initialFrame = f; shouldCenter = false }
        }

        window = OverlayPanel(
            contentRect: initialFrame,
            styleMask: [.nonactivatingPanel, .titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = ""
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.standardWindowButton(.closeButton)?.isHidden    = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden     = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = false
        window.interactive = false   // open as a click-through overlay; the status menu toggles it
        if shouldCenter { window.center() }
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true

        let visualEffect = NSVisualEffectView(frame: window.contentLayoutRect)
        visualEffect.material = .popover
        visualEffect.appearance = NSAppearance(named: .aqua)   // light frosted background for black-on-white text
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.autoresizingMask = [.width, .height]

        webView = WKWebViewWrapper(frame: visualEffect.bounds)
        webView.view.autoresizingMask = [.width, .height]
        visualEffect.addSubview(webView.view)
        window.contentView = visualEffect
        background = visualEffect
        super.init()
        window.delegate = self
        syncOverlayState()
    }

    // Shows the panel without activating Ghostbar, so a fullscreen app keeps its Space.
    func showAndFocus() {
        window.orderFrontRegardless()
        window.sharingType = .none
        guard window.interactive else { return }
        window.makeKey()
        window.makeFirstResponder(webView.view)
    }

    func toggleInteractive() {
        window.interactive.toggle()
        syncOverlayState()
        if window.interactive || !window.isVisible { showAndFocus() }
    }

    // Background opacity in click-through mode. The header and listen answers sit halfway
    // between this and fully opaque so they stay legible; interactive mode is fully opaque.
    var overlayOpacity: CGFloat {
        get { Self.savedOverlayOpacity }
        set {
            let v = min(max(newValue, Self.opacityRange.lowerBound), Self.opacityRange.upperBound)
            UserDefaults.standard.set(Double(v), forKey: "overlayOpacity")
            syncOverlayState()
        }
    }

    static var savedOverlayOpacity: CGFloat {
        CGFloat(UserDefaults.standard.object(forKey: "overlayOpacity") as? Double ?? 0.5)
    }

    private func syncOverlayState() {
        let overlay = !window.interactive
        background.alphaValue = overlay ? overlayOpacity : 1
        webView.sendOverlayState(overlay: overlay, opacity: overlayOpacity)
    }

    func windowDidResize(_ notification: Notification) { saveFrame() }
    func windowDidMove(_ notification: Notification)   { saveFrame() }
    func windowWillClose(_ notification: Notification) {}

    private func saveFrame() {
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: "windowFrame")
    }
}

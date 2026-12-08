import AppKit

final class PlayerWindow: NSWindow {
    var isFullscreenTransitioning = false
    var prepareForWindowTransition: (() -> Void)?
    var didZoom: (() -> Void)?
    private var frameBeforeFill: NSRect?

    var isFilled: Bool {
        guard !styleMask.contains(.fullScreen), let screen else { return false }
        return frame.integral == screen.visibleFrame.integral
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, styleMask.contains(.fullScreen),
           !event.isARepeat, attachedSheet == nil {
            toggleFullScreen(nil)
            return
        }
        if event.type == .leftMouseDown, event.clickCount == 2,
           !event.modifierFlags.contains(.control), styleMask.contains(.resizable),
           !styleMask.contains(.fullScreen), isInTitleBar(event.locationInWindow) {
            zoom(nil)
            return
        }
        super.sendEvent(event)
    }

    private func isInTitleBar(_ point: NSPoint) -> Bool {
        guard let contentView, point.y >= contentLayoutRect.maxY,
              contentView.bounds.contains(contentView.convert(point, from: nil)) else { return false }
        // The traffic-light buttons retain AppKit's native actions.
        return ![ButtonType.closeButton, .miniaturizeButton, .zoomButton].contains { type in
            guard let button = standardWindowButton(type), !button.isHidden else { return false }
            return button.bounds.contains(button.convert(point, from: nil))
        }
    }

    override func zoom(_ sender: Any?) {
        guard !isFullscreenTransitioning, !styleMask.contains(.fullScreen), let screen else { return }
        prepareForWindowTransition?()
        let target: NSRect
        if isFilled {
            guard let frameBeforeFill else { return }
            target = frameBeforeFill
            self.frameBeforeFill = nil
        } else {
            frameBeforeFill = frame
            target = screen.visibleFrame
        }
        spClearContentAspectConstraint()
        setFrame(target, display: true)
        didZoom?()
    }
}

final class PlayerWindowController: NSWindowController, NSWindowDelegate {
    private let playerVC: PlayerViewController
    var playerViewController: PlayerViewController { playerVC }

    // Empty windows use the welcome view's fixed 640x360 size. Cold launches
    // and Dock reopens return to this size; opening media lets
    // resizeWindowToVideoAspect choose a larger width within the screen bounds.
    static let defaultContentSize = WelcomeView.contentSize
    static let minimumWindowSize = NSSize(width: 480, height: 270)

    static func mediaContentSize(on screen: NSScreen?) -> NSSize {
        let vis = (screen ?? NSScreen.main)?.visibleFrame.size ?? .zero
        return LaunchWindowSize.mediaContentSize(visible: vis)
    }

    private static let audioOnlyExtensions: Set<String> =
        Set(SPDefaultPlayer.formats.filter { !$0.isVideo }.flatMap { $0.exts })

    init(deferCore: Bool = false, mediaSize: Bool = false) {
        let contentSize = mediaSize ? Self.mediaContentSize(on: NSScreen.main)
                                    : Self.defaultContentSize

        playerVC = PlayerViewController(deferCoreCreation: deferCore,
                                        contentSize: contentSize)
        let window = PlayerWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        spLaunchMark("NSWindow 已建")

        window.acceptsMouseMovedEvents = true
        // The video and empty scrim can drag the window without requiring the
        // title bar. Interactive controls opt out: buttons and sliders already
        // do so, the timeline overrides mouseDownCanMoveWindow, and transient
        // overlays pass hit testing through.
        window.isMovableByWindowBackground = true

        window.backgroundColor = .black
        window.titlebarAppearsTransparent = true
        window.center()
        // The app name is identical across locales. Use a literal during bootstrap
        // to avoid loading the localization catalog before the first window appears.
        // A media filename replaces it on open; idle states use L("app.displayName").
        window.title = "Khua"
        window.minSize = Self.minimumWindowSize
        window.isReleasedWhenClosed = false

        window.isRestorable = false
        spLaunchMark("窗口属性已设")
        super.init(window: window)
        window.prepareForWindowTransition = { [weak playerVC] in playerVC?.prepareForWindowTransition() }
        window.didZoom = { [weak playerVC] in playerVC?.windowDidZoom() }
        window.contentViewController = playerVC
        spLaunchMark("contentVC 已挂（含 loadView）")
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("PlayerWindowController: no coder path") }

    // AppDelegate owns multi-window close semantics: destroy non-final windows
    // and return the final one to the welcome state. Without a callback, keep
    // the conservative single-window behavior of stopping and showing welcome.
    var onWillClose: (@MainActor (PlayerWindowController) -> Void)?

    func windowWillEnterFullScreen(_ notification: Notification) {
        beginFullscreenTransition(notification)
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        beginFullscreenTransition(notification)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        if let window = notification.object as? PlayerWindow { endFullscreenTransition(window) }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        if let window = notification.object as? PlayerWindow { endFullscreenTransition(window) }
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        if let window = window as? PlayerWindow { endFullscreenTransition(window) }
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        if let window = window as? PlayerWindow { endFullscreenTransition(window) }
    }

    private func beginFullscreenTransition(_ notification: Notification) {
        guard let window = notification.object as? PlayerWindow else { return }
        window.isFullscreenTransitioning = true
        if spDebugEnabled { NSLog("[UI] %@", notification.name.rawValue) }
        playerVC.windowWillChangeFullscreen()
    }

    private func endFullscreenTransition(_ window: PlayerWindow) {
        window.isFullscreenTransitioning = false
        if spDebugEnabled { NSLog("[UI] Fullscreen transition finished: %d", window.styleMask.contains(.fullScreen)) }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, !window.isFullscreenTransitioning else { return }
            self.playerVC.windowDidChangeFullscreen()
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let onWillClose {
            onWillClose(self)
        } else {
            playerVC.handleWindowClose()
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        playerVC.rememberResizedVideoWindow()
    }

    func open(url: URL) {

        prepareContentSizeBeforeFirstShow(for: url)

        window?.makeKeyAndOrderFront(nil)
        playerVC.open(url: url)
    }

    private func prepareContentSizeBeforeFirstShow(for url: URL) {
        guard let window, !window.isVisible,
              !window.styleMask.contains(.fullScreen) else { return }
        let target = Self.audioOnlyExtensions.contains(url.pathExtension.lowercased())
            ? Self.defaultContentSize
            : Self.mediaContentSize(on: window.screen)
        let current = window.contentRect(forFrameRect: window.frame).size
        guard abs(current.width - target.width) >= 1
                || abs(current.height - target.height) >= 1 else { return }

        if NSApp.windows.contains(where: { $0 !== window && $0.isVisible }) {
            window.spSetContentSizeKeepingCenter(target)
        } else {
            window.setContentSize(target)
            window.center()
        }
    }

    func showWindowForReopen() {
        guard let window else { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        if !playerVC.hasOpenMedia, !window.styleMask.contains(.fullScreen) {
            // Closing already restores this size. Avoid an equal-size AppKit
            // mutation; exact comparison still repairs fractional mismatches.
            let current = window.contentRect(forFrameRect: window.frame).size
            if current != Self.defaultContentSize {
                window.setContentSize(Self.defaultContentSize)
            }
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        playerVC.noteWindowReexposed() // Retry work suppressed while the window was closed.
        if spDebugEnabled {
            NSLog("[UI] 热重开亮相耗时 %.1fms（进程常驻，Dock 点击→窗口上屏）",
                  (CFAbsoluteTimeGetCurrent() - t0) * 1000)
        }
    }
}

extension NSWindow {

    func spClearContentAspectConstraint() {
        // Unit resize increments clear the aspect constraint. Assigning a zero
        // aspect ratio can leave zero increments in AppKit's fullscreen restore.
        let unit = NSSize(width: 1, height: 1)
        if contentAspectRatio != .zero || contentResizeIncrements != unit {
            contentResizeIncrements = unit
        }
    }

    func spSetContentSizeKeepingCenter(_ size: NSSize) {
        let before = frame
        setContentSize(size)
        var origin = NSPoint(x: (before.midX - frame.width / 2).rounded(),
                             y: (before.midY - frame.height / 2).rounded())
        if let vis = (screen ?? NSScreen.main)?.visibleFrame {
            origin.x = max(vis.minX, min(origin.x, vis.maxX - frame.width))
            origin.y = max(vis.minY, min(origin.y, vis.maxY - frame.height))
        }
        setFrameOrigin(origin)
    }
}

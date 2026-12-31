import AppKit
import SwiftUI

enum BrowserChrome {
    /// Height of the row that holds the window controls and tabs.
    static let tabRowHeight: CGFloat = 40
    static let tabHeight: CGFloat = 30
    static let navigationBarHeight: CGFloat = 46
    static let compactBandHeight: CGFloat = 36
    static let compactTabHeight: CGFloat = 30
    static let compactTabInset: CGFloat = 5
    static let compactIconSlot: CGFloat = 20
    static let compactIconSpacing: CGFloat = 2
    static let sidebarWidth: CGFloat = 236
    static let sidebarTabHeight: CGFloat = 32
    /// Inset shared by the navigation bar and the page, so their edges line up.
    static let edgeInset: CGFloat = 8

    static let windowButtonSize: CGFloat = 14
    static let windowButtonSpacing: CGFloat = 23

    /// Height of the top row the window controls are centered in for a tab layout.
    static func titlebarHeight(for layout: TabLayout) -> CGFloat {
        layout == .horizontal ? tabRowHeight : navigationBarHeight
    }

    /// Matches the vertical inset so the window controls sit equally far from the top and left edges.
    static func windowButtonLeading(titlebarHeight: CGFloat) -> CGFloat {
        (titlebarHeight - windowButtonSize) / 2
    }

    static func windowButtonsTrailing(titlebarHeight: CGFloat) -> CGFloat {
        windowButtonLeading(titlebarHeight: titlebarHeight) + windowButtonSpacing * 2 + windowButtonSize
    }
}

enum TabLayout: String, CaseIterable, Identifiable {
    case compact
    case horizontal
    case vertical

    static let storageKey = "tabLayout"
    /// Whether the tab strip or sidebar is hidden, leaving the navigation bar as the window's top row.
    static let hiddenStorageKey = "tabsHidden"

    var id: Self { self }

    var title: String {
        switch self {
            case .compact: String(localized: "Compact")
            case .horizontal: String(localized: "Horizontal")
            case .vertical: String(localized: "Vertical")
        }
    }

    var menuTitle: String { "Use \(title) Tabs" }

    var toggled: TabLayout { self == .vertical ? .horizontal : .vertical }
}

/// A missing browser model can also mean the window is still attaching. Only
/// explicitly marked secondary scenes can be closed without a tab count.
struct AuxiliaryWindowMarker: NSViewRepresentable {
    private static let markers = NSHashTable<NSView>.weakObjects()

    static func contains(_ window: NSWindow) -> Bool {
        markers.allObjects.contains { $0.window === window }
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        Self.markers.add(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

/// SwiftUI still installs the native performClose: item for WindowGroup when
/// replacing .saveItem. Route that one item instead of registering a second ⌘W.
@MainActor
final class BrowserCloseCommand: NSObject, NSMenuItemValidation {
    static let shared = BrowserCloseCommand()
    private weak var profiles: ProfileStore?
    private var lastKeyDown: TimeInterval?

    func install(profiles: ProfileStore) {
        self.profiles = profiles
        let center = NotificationCenter.default
        center.removeObserver(self)
        for name in [NSApplication.didFinishLaunchingNotification, NSWindow.didBecomeKeyNotification,
                     NSMenu.didBeginTrackingNotification] {
            center.addObserver(self, selector: #selector(routeCloseItem(_:)), name: name, object: nil)
        }
        // SwiftUI can rebuild the File menu as scenes and focus change.
        center.addObserver(self, selector: #selector(itemAdded(_:)), name: NSMenu.didAddItemNotification, object: nil)
    }

    @objc private func routeCloseItem(_ note: Notification) {
        if let menu = note.object as? NSMenu, menu.supermenu !== NSApp.mainMenu { return }
        for menu in NSApp.mainMenu?.items.compactMap(\.submenu) ?? [] {
            for item in menu.items { route(item) }
        }
    }

    @objc private func itemAdded(_ note: Notification) {
        guard let menu = note.object as? NSMenu, let main = NSApp?.mainMenu, menu.supermenu === main,
              let index = note.userInfo?["NSMenuItemIndex"] as? Int, let item = menu.item(at: index) else { return }
        route(item)
    }

    private func route(_ item: NSMenuItem) {
        if item.action == #selector(NSWindow.performClose(_:)) {
            item.target = self
            item.action = #selector(closeTabOrWindow(_:))
        }
        guard item.target === self, let window = NSApp.keyWindow else { return }
        item.title = profiles?.browser(for: window) == nil ? String(localized: "Close Window") : String(localized: "Close Tab")
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let window = NSApp.keyWindow else { return false }
        return window.attachedSheet == nil && NSApp.modalWindow == nil
            && (profiles?.browser(for: window) != nil || Self.canCloseWithoutTabs(window))
    }

    @objc func closeTabOrWindow(_ sender: NSMenuItem) {
        guard let window = NSApp.keyWindow else { return }
        perform(in: window, browser: profiles?.browser(for: window), event: NSApp.currentEvent)
    }

    private static func canCloseWithoutTabs(_ window: NSWindow) -> Bool {
        AuxiliaryWindowMarker.contains(window) || window is NSPanel || window.sheetParent != nil
    }

    /// Input sources can produce a different character while Command is held.
    /// Use the command character first so an undo key can never fall through to close.
    static func shortcut(_ event: NSEvent) -> String? {
        let modifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        guard event.type == .keyDown, event.modifierFlags.intersection(modifiers) == .command else { return nil }
        if let key = event.characters?.lowercased(), key.count == 1, key.first?.isASCII == true { return key }
        return event.charactersIgnoringModifiers?.lowercased()
    }

    private func accepts(_ event: NSEvent?, in window: NSWindow) -> Bool {
        guard window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        guard let event, event.type == .keyDown else { return true }
        // Compare event identity, not elapsed time. Two rapid, distinct presses are valid.
        return !event.isARepeat && event.timestamp != lastKeyDown
            && (event.window == nil || event.window === window)
    }

    /// A native performClose: already asks the delegate about the last tab. Do
    /// not recursively request another window close while answering it.
    func interceptNativeClose(_ event: NSEvent, browser: BrowserModel) -> Bool {
        guard Self.shortcut(event) == "w" else { return false }
        guard let window = browser.window, accepts(event, in: window) else { return true }
        if browser.tabs.count == 1 {
            guard browser.exitActivePageFullscreen() else { return false }
            lastKeyDown = event.timestamp
        } else {
            perform(in: window, browser: browser, event: event)
        }
        return true
    }

    /// Never turn a missing/stale tab target into a request to close a browser window.
    func perform(in window: NSWindow, browser: BrowserModel?, event: NSEvent?) {
        guard accepts(event, in: window) else { return }
        if let browser, browser.window === window {
            browser.closeActiveTab()
        } else if let browser, browser.activeTab?.webView?.window === window {
            // WebKit's temporary fullscreen window must never close the underlying tab.
            browser.exitActivePageFullscreen()
        } else if browser == nil, Self.canCloseWithoutTabs(window) {
            window.performClose(nil)
        } else {
            return
        }
        // A last-tab performClose synchronously consults our window delegate above.
        if let event, event.type == .keyDown { lastKeyDown = event.timestamp }
    }
}

/// Lets SwiftUI keep handling window lifecycle while intercepting native close requests for browser shortcuts.
final class BrowserWindowCloseDelegate: NSObject, NSWindowDelegate {
    nonisolated(unsafe) weak var forwardedDelegate: NSWindowDelegate?
    var handleClose: (() -> Bool)?

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if handleClose?() == true { return false }
        return forwardedDelegate?.windowShouldClose?(sender) ?? true
    }

    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions)
        -> NSApplication.PresentationOptions {
        var options = forwardedDelegate?.window?(window, willUseFullScreenPresentationOptions: proposedOptions)
            ?? proposedOptions
        if options.contains(.autoHideMenuBar) { options.insert(.autoHideToolbar) }
        return options
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || forwardedDelegate?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        if let forwardedDelegate, forwardedDelegate.responds(to: selector) { return forwardedDelegate }
        return super.forwardingTarget(for: selector)
    }
}

/// Keeps the window controls centered in the tab row, which is taller than the default title bar, and reports
/// the window it's in and when the user closes it.
struct WindowChromeConfigurator: NSViewRepresentable {
    let titlebarHeight: CGFloat
    @Binding var isFullScreen: Bool
    var fullScreenAccessory: AnyView?
    var fullScreenAccessoryHeight: CGFloat
    var onWindowChange: (NSWindow?) -> Void = { _ in }
    var handleKeyDown: ((NSEvent) -> Bool)?
    var handleNativeClose: (() -> Bool)?
    var onClose: () -> Void = {}

    func makeNSView(context: Context) -> WindowChromeView {
        let view = WindowChromeView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: WindowChromeView, context: Context) {
        view.onFullScreenChange = { isFullScreen = $0 }
        view.onWindowChange = onWindowChange
        view.onClose = onClose
        view.handleKeyDown = handleKeyDown
        view.handleNativeClose = handleNativeClose
        view.titlebarHeight = titlebarHeight
        view.updateFullScreenAccessory(fullScreenAccessory, height: fullScreenAccessoryHeight)
    }
}

final class WindowChromeView: NSView {
    var onFullScreenChange: ((Bool) -> Void)?
    var onWindowChange: ((NSWindow?) -> Void)?
    var onClose: (() -> Void)?
    var handleKeyDown: ((NSEvent) -> Bool)?
    var handleNativeClose: (() -> Bool)?
    private var keyMonitor: Any?
    private var fullScreenAccessoryController: NSTitlebarAccessoryViewController?
    private let closeDelegate = BrowserWindowCloseDelegate()
    private weak var observedWindow: NSWindow?
    var titlebarHeight = BrowserChrome.tabRowHeight {
        didSet {
            if titlebarHeight != oldValue { layoutWindowButtons() }
        }
    }
    private var observers: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if observedWindow !== window {
            removeFullScreenAccessory(from: observedWindow)
        }
        if observedWindow?.delegate === closeDelegate {
            observedWindow?.delegate = closeDelegate.forwardedDelegate
        }
        observedWindow = window
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        onWindowChange?(window)
        guard let window else { return }
        closeDelegate.handleClose = { [weak self] in self?.handleNativeClose?() == true }
        installCloseDelegateIfNeeded()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handleKeyDown?(event) == true }
            return handled ? nil : event
        }
        window.isMovableByWindowBackground = false
        // Only explicit drag surfaces may start a window drag.
        window.isMovable = false

        let names: [Notification.Name] = [
            NSWindow.didResizeNotification,
            NSWindow.didEndLiveResizeNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didChangeScreenNotification,
        ]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name == NSWindow.didBecomeKeyNotification { self?.installCloseDelegateIfNeeded() }
                    if name == NSWindow.didEnterFullScreenNotification {
                        DispatchQueue.main.async { [weak self] in self?.alignFullScreenToolbar() }
                    }
                    self?.layoutWindowButtons()
                }
            }
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onClose?() }
        })
        DispatchQueue.main.async { [weak self] in
            self?.installCloseDelegateIfNeeded()
            self?.layoutWindowButtons()
        }
    }

    func updateFullScreenAccessory(_ content: AnyView?, height: CGFloat) {
        guard let window, window.styleMask.contains(.fullScreen), let content else {
            removeFullScreenAccessory(from: observedWindow)
            return
        }
        if let host = fullScreenAccessoryController?.view as? NSHostingView<AnyView> {
            host.rootView = content
            if host.frame.height != height { host.setFrameSize(NSSize(width: host.frame.width, height: height)) }
            return
        }
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: window.frame.width, height: height)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .bottom
        accessory.fullScreenMinHeight = 0
        accessory.automaticallyAdjustsSize = false
        accessory.view = host
        fullScreenAccessoryController = accessory
        window.addTitlebarAccessoryViewController(accessory)
    }

    private func removeFullScreenAccessory(from window: NSWindow?) {
        guard let accessory = fullScreenAccessoryController else { return }
        fullScreenAccessoryController = nil
        if let window, let index = window.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
    }

    // AppKit sometimes moves the toolbar into its reveal window one full row
    // outside the titlebar. Leave the reveal window and its animation untouched.
    private func alignFullScreenToolbar() {
        guard let window, window.styleMask.contains(.fullScreen),
              var row = window.toolbar?.items.first?.view,
              let revealWindow = row.window, revealWindow !== window else { return }
        while let parent = row.superview {
            if row.frame.size == parent.bounds.size, row.frame.minY == parent.bounds.maxY,
               row.frame.height == titlebarHeight, row.frame.width == revealWindow.frame.width {
                row.setFrameOrigin(parent.bounds.origin)
                return
            }
            row = parent
        }
    }

    private func installCloseDelegateIfNeeded() {
        guard let window, window.delegate !== closeDelegate else { return }
        closeDelegate.forwardedDelegate = window.delegate
        window.delegate = closeDelegate
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func layoutWindowButtons() {
        guard let window else { return }
        let isFullScreen = window.styleMask.contains(.fullScreen)
        if let onFullScreenChange {
            DispatchQueue.main.async { onFullScreenChange(isFullScreen) }
        }

        guard !isFullScreen else { return }

        guard let closeButton = window.standardWindowButton(.closeButton),
              let titlebarView = closeButton.superview,
              let titlebarContainer = titlebarView.superview else { return }

        let height = titlebarHeight
        let containerFrame = NSRect(x: titlebarContainer.frame.minX,
                                    y: window.frame.height - height,
                                    width: BrowserChrome.windowButtonsTrailing(titlebarHeight: height) + 4,
                                    height: height)
        if titlebarContainer.frame != containerFrame {
            titlebarContainer.frame = containerFrame
        }

        let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        for (index, type) in buttonTypes.enumerated() {
            guard let button = window.standardWindowButton(type) else { continue }
            let origin = NSPoint(
                x: BrowserChrome.windowButtonLeading(titlebarHeight: height)
                    + CGFloat(index) * BrowserChrome.windowButtonSpacing,
                y: ((titlebarView.bounds.height - button.frame.height) / 2).rounded()
            )
            if button.frame.origin != origin {
                button.setFrameOrigin(origin)
            }
        }
    }
}

extension BrowserChrome {
    /// Laid over the window's glass in a private window, so it reads as different at a glance.
    static let privateTint = Color(red: 0.11, green: 0.08, blue: 0.20).opacity(0.72)
}

extension View {
    /// A private window's tabs, toolbar, and new tab page are always dark. Its pages keep the system appearance.
    @ViewBuilder
    func privateChrome(_ isPrivate: Bool) -> some View {
        if isPrivate {
            environment(\.colorScheme, .dark)
        } else {
            self
        }
    }
}

/// An explicit drag target for empty toolbar space.
struct BrowserWindowDragArea: View {
    var sharedRestoreFrame: Binding<NSRect?>? = nil
    @State private var localRestoreFrame: NSRect?

    var body: some View {
        DragSurface(restoreFrame: sharedRestoreFrame ?? $localRestoreFrame)
            .accessibilityHidden(true)
    }

    private struct DragSurface: NSViewRepresentable {
        let restoreFrame: Binding<NSRect?>

        func makeNSView(context: Context) -> DragView { DragView() }
        func updateNSView(_ view: DragView, context: Context) {
            view.restoreFrame = restoreFrame
        }
    }

    private final class DragView: NSView {
        var restoreFrame: Binding<NSRect?>?
        private var pendingDrag: NSEvent?
        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            pendingDrag = nil
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            if event.clickCount == 2, let visibleFrame = window.screen?.visibleFrame {
                if window.frame == visibleFrame, let frame = restoreFrame?.wrappedValue {
                    restoreFrame?.wrappedValue = nil
                    window.setFrame(frame, display: true, animate: true)
                } else if window.frame != visibleFrame {
                    restoreFrame?.wrappedValue = window.frame
                    window.setFrame(visibleFrame, display: true, animate: true)
                }
            } else if event.clickCount == 1 {
                if window.frame == window.screen?.visibleFrame, restoreFrame?.wrappedValue != nil {
                    // Restore a filled window only when the click turns into a drag.
                    pendingDrag = event
                } else {
                    window.performDrag(with: event)
                }
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let mouseDown = pendingDrag else { return }
            pendingDrag = nil

            if window.frame == window.screen?.visibleFrame, var restored = restoreFrame?.wrappedValue {
                let current = window.frame
                let start = window.convertPoint(toScreen: mouseDown.locationInWindow)
                let fraction = min(1, max(0, (start.x - current.minX) / current.width))
                restored.origin = NSPoint(x: start.x - restored.width * fraction,
                                          y: current.maxY - restored.height)
                restoreFrame?.wrappedValue = nil
                window.setFrame(restored, display: true)
            }

            window.performDrag(with: mouseDown)
        }

        override func mouseUp(with event: NSEvent) {
            pendingDrag = nil
        }
    }
}

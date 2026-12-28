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
            case .compact: "Compact"
            case .horizontal: "Horizontal"
            case .vertical: "Vertical"
        }
    }

    var menuTitle: String { "Use \(title) Tabs" }

    var toggled: TabLayout { self == .vertical ? .horizontal : .vertical }
}

/// Keeps the window controls centered in the tab row, which is taller than the default title bar, and reports
/// the window it's in and when the user closes it.
struct WindowChromeConfigurator: NSViewRepresentable {
    let titlebarHeight: CGFloat
    @Binding var isFullScreen: Bool
    var onWindowChange: (NSWindow?) -> Void = { _ in }
    var handleKeyDown: ((NSEvent) -> Bool)?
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
        view.titlebarHeight = titlebarHeight
    }
}

final class WindowChromeView: NSView {
    var onFullScreenChange: ((Bool) -> Void)?
    var onWindowChange: ((NSWindow?) -> Void)?
    var onClose: (() -> Void)?
    var handleKeyDown: ((NSEvent) -> Bool)?
    private var keyMonitor: Any?
    var titlebarHeight = BrowserChrome.tabRowHeight {
        didSet {
            if titlebarHeight != oldValue { layoutWindowButtons() }
        }
    }
    private var observers: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        onWindowChange?(window)
        guard let window else { return }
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
                MainActor.assumeIsolated { self?.layoutWindowButtons() }
            }
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onClose?() }
        })
        DispatchQueue.main.async { [weak self] in self?.layoutWindowButtons() }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func layoutWindowButtons() {
        guard let window else { return }
        let isFullScreen = window.styleMask.contains(.fullScreen)
        if let onFullScreenChange {
            DispatchQueue.main.async { onFullScreenChange(isFullScreen) }
        }

        guard !isFullScreen,
              let closeButton = window.standardWindowButton(.closeButton),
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

import AppKit
import WebKit

/// WebKit exposes inspectability publicly, but these hooks for its local Inspector use private API.
/// Every selector is checked first, so the Inspector just stays unavailable if WebKit changes.
@MainActor
enum WebInspector {
    /// Adds Inspect Element to the page's context menu.
    static func enableDeveloperExtras(in configuration: WKWebViewConfiguration) {
        let preferences = configuration.preferences
        guard preferences.responds(to: NSSelectorFromString("_setDeveloperExtrasEnabled:")) else { return }
        preferences.setValue(true, forKey: "developerExtrasEnabled")
    }

    /// Opens the Inspector docked in the page, or in its own window if that's where the user last put it.
    static func show(for webView: WKWebView) {
        let showSelector = NSSelectorFromString("show")
        guard webView.isInspectable, let inspector = inspector(for: webView), inspector.responds(to: showSelector) else {
            NSSound.beep()
            return
        }
        inspector.perform(showSelector)
    }

    /// Whether the Inspector is open for the page, docked or in its own window.
    static func isOpen(for webView: WKWebView) -> Bool {
        guard let inspector = inspector(for: webView),
              inspector.responds(to: NSSelectorFromString("isConnected")) else { return false }
        return inspector.value(forKey: "isConnected") as? Bool ?? false
    }

    static func dockedView(for webView: WKWebView) -> NSView? {
        guard let parent = webView.superview, parent.subviews.count > 1,
              let inspector = inspector(for: webView),
              let frontend = frontend(for: inspector), frontend.superview === parent else { return nil }
        return frontend
    }

    private static func frontend(for inspector: NSObject) -> WKWebView? {
        guard inspector.responds(to: NSSelectorFromString("inspectorWebView")) else { return nil }
        return inspector.value(forKey: "inspectorWebView") as? WKWebView
    }

    private static func inspector(for webView: WKWebView) -> NSObject? {
        let inspectorSelector = NSSelectorFromString("_inspector")
        guard webView.responds(to: inspectorSelector) else { return nil }
        return webView.perform(inspectorSelector)?.takeUnretainedValue() as? NSObject
    }
}

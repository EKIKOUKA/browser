import AppKit
import WebKit

/// A tab as extensions see it, through the `tabs` API. Each tab keeps one, so extensions see the same tab
/// whenever they ask, even while it's suspended.
@MainActor
final class WebExtensionTab: NSObject, WKWebExtensionTab {
    weak var tab: BrowserTab?

    private var browser: BrowserModel? {
        tab?.browser
    }

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        browser?.extensionWindow
    }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        guard let tab, let index = browser?.tabs.firstIndex(where: { $0 === tab }) else { return NSNotFound }
        return index
    }

    func parentTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        browser?.tab(withID: tab?.openerID)?.extensionTab
    }

    func webView(for context: WKWebExtensionContext) -> WKWebView? {
        tab?.webView
    }

    func title(for context: WKWebExtensionContext) -> String? {
        tab?.title
    }

    func isPinned(for context: WKWebExtensionContext) -> Bool {
        tab?.isPinned ?? false
    }

    func setPinned(_ pinned: Bool, for context: WKWebExtensionContext,
                   completionHandler: @escaping ((any Error)?) -> Void) {
        if let tab { browser?.setPinned(pinned, for: tab.id) }
        completionHandler(nil)
    }

    func size(for context: WKWebExtensionContext) -> CGSize {
        tab?.contentView.bounds.size ?? .zero
    }

    func zoomFactor(for context: WKWebExtensionContext) -> Double {
        tab?.pageZoom ?? 1
    }

    func setZoomFactor(_ zoomFactor: Double, for context: WKWebExtensionContext,
                       completionHandler: @escaping ((any Error)?) -> Void) {
        tab?.setZoom(zoomFactor)
        completionHandler(nil)
    }

    func url(for context: WKWebExtensionContext) -> URL? {
        tab?.url
    }

    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool {
        !(tab?.isLoading ?? false)
    }

    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        tab?.load(url)
        completionHandler(nil)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext,
                completionHandler: @escaping ((any Error)?) -> Void) {
        if fromOrigin, tab?.webView != nil {
            tab?.reloadPage(fromOrigin: true)
        } else {
            tab?.reload()
        }
        completionHandler(nil)
    }

    func goBack(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        tab?.goBack()
        completionHandler(nil)
    }

    func goForward(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        tab?.webView?.goForward()
        completionHandler(nil)
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let tab, let browser {
            browser.activeTabID = tab.id
            browser.window?.makeKeyAndOrderFront(nil)
        }
        completionHandler(nil)
    }

    func isSelected(for context: WKWebExtensionContext) -> Bool {
        guard let tab else { return false }
        return browser?.activeTabID == tab.id
    }

    func duplicate(using configuration: WKWebExtension.TabConfiguration, for context: WKWebExtensionContext,
                   completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void) {
        guard let tab, let browser else { return completionHandler(nil, nil) }
        browser.duplicateTab(tab.id)
        completionHandler(browser.activeTab?.extensionTab, nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let tab { browser?.closeTab(tab.id) }
        completionHandler(nil)
    }
}

/// A window as extensions see it, through the `windows` API.
@MainActor
final class WebExtensionWindow: NSObject, WKWebExtensionWindow {
    weak var browser: BrowserModel?

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        browser?.tabs.map(\.extensionTab) ?? []
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        browser?.activeTab?.extensionTab
    }

    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType {
        .normal
    }

    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        guard let window = browser?.window else { return .normal }
        if window.isMiniaturized { return .minimized }
        if window.styleMask.contains(.fullScreen) { return .fullscreen }
        return window.isZoomed ? .maximized : .normal
    }

    func setWindowState(_ state: WKWebExtension.WindowState, for context: WKWebExtensionContext,
                        completionHandler: @escaping ((any Error)?) -> Void) {
        guard let window = browser?.window else { return completionHandler(nil) }
        let isFullScreen = window.styleMask.contains(.fullScreen)
        switch state {
        case .minimized:
            window.miniaturize(nil)
        case .fullscreen:
            if !isFullScreen { window.toggleFullScreen(nil) }
        case .maximized:
            if window.isMiniaturized { window.deminiaturize(nil) }
            if !window.isZoomed { window.zoom(nil) }
        case .normal:
            if window.isMiniaturized { window.deminiaturize(nil) }
            if isFullScreen { window.toggleFullScreen(nil) }
        @unknown default:
            break
        }
        completionHandler(nil)
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool {
        browser?.isPrivate ?? false
    }

    func screenFrame(for context: WKWebExtensionContext) -> CGRect {
        browser?.window?.screen?.frame ?? NSScreen.main?.frame ?? .zero
    }

    func frame(for context: WKWebExtensionContext) -> CGRect {
        browser?.window?.frame ?? .zero
    }

    func setFrame(_ frame: CGRect, for context: WKWebExtensionContext,
                  completionHandler: @escaping ((any Error)?) -> Void) {
        browser?.window?.setFrame(frame, display: true, animate: true)
        completionHandler(nil)
    }

    func focus(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        browser?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        browser?.window?.performClose(nil)
        completionHandler(nil)
    }
}

/// Answers what extensions ask the browser for: its windows and tabs, new tabs and windows, permissions, and
/// popovers.
@MainActor
final class WebExtensionControllerDelegate: NSObject, WKWebExtensionControllerDelegate {
    weak var store: WebExtensionStore?

    func webExtensionController(_ controller: WKWebExtensionController,
                                openWindowsFor extensionContext: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        store?.windows().map(\.extensionWindow) ?? []
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                focusedWindowFor extensionContext: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        store?.focusedBrowser?.extensionWindow
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openNewTabUsing configuration: WKWebExtension.TabConfiguration,
                                for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void) {
        guard let store else { return completionHandler(nil, nil) }
        let browser = (configuration.window as? WebExtensionWindow)?.browser
            ?? store.focusedBrowser ?? store.windows().first
        guard let browser else {
            store.openWindow(configuration.url.map { [$0] } ?? [])
            return completionHandler(nil, nil)
        }
        let previousID = browser.activeTabID
        browser.open(configuration.url ?? URL(string: "about:blank")!, inNewTab: true)
        guard let tab = browser.activeTab else { return completionHandler(nil, nil) }
        if configuration.shouldBePinned { browser.setPinned(true, for: tab.id) }
        if !configuration.shouldBeActive, let previousID { browser.activeTabID = previousID }
        completionHandler(tab.extensionTab, nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
                                for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping ((any WKWebExtensionWindow)?, (any Error)?) -> Void) {
        guard let store else { return completionHandler(nil, nil) }
        let existing = Set(store.windows().map(ObjectIdentifier.init))
        store.openWindow(configuration.tabURLs)
        // SwiftUI opens the window on its next update, and the window registers when it appears.
        Task { @MainActor in
            for _ in 0..<40 {
                if let browser = store.windows().first(where: { !existing.contains(ObjectIdentifier($0)) }) {
                    return completionHandler(browser.extensionWindow, nil)
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            completionHandler(nil, nil)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openOptionsPageFor extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping ((any Error)?) -> Void) {
        store?.openOptions(for: extensionContext)
        completionHandler(nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissions permissions: Set<WKWebExtension.Permission>,
                                in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void) {
        Task {
            let isAllowed = await WebExtensionPrompts.askForAccess(
                extensionContext, to: WebExtensionPrompts.describe(permissions, patterns: []),
                in: (tab as? WebExtensionTab)?.tab?.browser?.window)
            completionHandler(isAllowed ? permissions : [], nil)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionToAccess urls: Set<URL>,
                                in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping (Set<URL>, Date?) -> Void) {
        Task {
            let hosts = Set(urls.compactMap { $0.host() }).sorted()
            let isAllowed = await WebExtensionPrompts.askForAccess(
                extensionContext, to: [WebExtensionPrompts.siteAccess(hosts)],
                in: (tab as? WebExtensionTab)?.tab?.browser?.window)
            completionHandler(isAllowed ? urls : [], nil)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
                                in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void) {
        Task {
            let isAllowed = await WebExtensionPrompts.askForAccess(
                extensionContext, to: WebExtensionPrompts.describe([], patterns: matchPatterns),
                in: (tab as? WebExtensionTab)?.tab?.browser?.window)
            completionHandler(isAllowed ? matchPatterns : [], nil)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController, didUpdate action: WKWebExtension.Action,
                                forExtensionContext context: WKWebExtensionContext) {
        store?.actionDidChange()
    }

    /// Shows the extension's popover under its toolbar button, or under the toolbar when the button isn't showing.
    func webExtensionController(_ controller: WKWebExtensionController,
                                presentActionPopup action: WKWebExtension.Action,
                                for context: WKWebExtensionContext,
                                completionHandler: @escaping ((any Error)?) -> Void) {
        guard let popover = action.popupPopover else { return completionHandler(nil) }
        if let anchor = store?.popupAnchor, anchor.window?.isVisible == true {
            popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        } else if let contentView = (store?.focusedBrowser ?? store?.windows().first)?.window?.contentView {
            let rect = NSRect(x: contentView.bounds.maxX - 60, y: contentView.bounds.maxY - 80, width: 1, height: 1)
            popover.show(relativeTo: rect, of: contentView, preferredEdge: .minY)
        }
        completionHandler(nil)
        #if DEBUG
        if let popupWebView = action.popupWebView { Self.diagnose(popupWebView, name: context.webExtension.displayName) }
        #endif
    }

    #if DEBUG
    /// Logs what the popover's page gets from the extension APIs it most often waits on, to find one that hangs.
    private static func diagnose(_ webView: WKWebView, name: String?) {
        let documentProbe = """
        JSON.stringify({
            state: document.readyState,
            textLength: document.body?.innerText.length ?? 0,
            extensionAPI: !!(globalThis.browser ?? globalThis.chrome)?.runtime
        })
        """
        let apiProbe = """
        const check = async (label, operation) => {
            let timer;
            try {
                const result = await Promise.race([
                    Promise.resolve().then(operation),
                    new Promise((_, reject) => { timer = setTimeout(() => reject(new Error('timed out')), 2500); }),
                ]);
                return label + ': ' + String(result);
            } catch (error) {
                return label + ': ' + String(error);
            } finally {
                clearTimeout(timer);
            }
        };
        const api = globalThis.browser ?? globalThis.chrome;
        if (!api?.runtime) return 'Extension API unavailable in this document';
        return JSON.stringify(await Promise.all([
            check('active tabs', async () => (await api.tabs.query({active: true, currentWindow: true})).length),
            check('current window', async () => (await api.windows.getCurrent()).id),
            check('storage keys', async () => Object.keys(await api.storage.local.get(null)).length),
            ...(['gighmmpiobklfepjocnamgkkbiglidom', 'bgnkhhnnamicmpeenaelnjfhikgbkllg'].includes(api.runtime.id) ? [
                check('background ping', async () => (await api.runtime.sendMessage({ athasDiagnostic: 'backgroundPing' })) === 'pong'),
            ] : []),
            ...(api.runtime.id === 'gighmmpiobklfepjocnamgkkbiglidom' ? [
                check('AdBlock readiness', async () => typeof await api.runtime.sendMessage({ command: 'testing.getReadyState' })),
            ] : []),
        ]));
        """
        Task { @MainActor [weak webView] in
            try? await Task.sleep(for: .seconds(1))
            guard let webView, webView.window?.isVisible == true else { return }
            let label = name ?? "?"
            do {
                let document = try await webView.evaluateJavaScript(documentProbe, in: nil, contentWorld: .page)
                WebExtensionStore.log.notice("Popup document \(label, privacy: .public): \(String(describing: document ?? "nil"), privacy: .public)")
                let result = try await webView.callAsyncJavaScript(apiProbe, contentWorld: .page)
                WebExtensionStore.log.notice("Popup APIs \(label, privacy: .public): \(String(describing: result ?? "nil"), privacy: .public)")
            } catch {
                WebExtensionStore.log.notice("Popup diagnostics \(label, privacy: .public) unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
    #endif
}

/// The questions extensions make the browser ask: whether to add one, and whether it may do more.
@MainActor
enum WebExtensionPrompts {
    static func confirmInstall(_ webExtension: WKWebExtension, in window: NSWindow?) async -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Add “\(WebExtensionStore.name(of: webExtension))”?")
        let access = describe(webExtension.requestedPermissions, patterns: webExtension.allRequestedMatchPatterns)
        var details = access.isEmpty ? [String(localized: "It doesn’t need access to your data.")]
                                     : [String(localized: "It can:")] + access.map { "• \($0)" }
        if let description = webExtension.displayDescription, !description.isEmpty {
            details.insert(description + "\n", at: 0)
        }
        alert.informativeText = details.joined(separator: "\n")
        alert.icon = webExtension.icon(for: CGSize(width: 64, height: 64))
        alert.addButton(withTitle: String(localized: "Add Extension"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return await present(alert, in: window) == .alertFirstButtonReturn
    }

    static func askForAccess(_ context: WKWebExtensionContext, to access: [String], in window: NSWindow?) async -> Bool {
        guard !access.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = String(localized: "Allow “\(WebExtensionStore.name(of: context.webExtension))” to do more?")
        alert.informativeText = ([String(localized: "It’s asking to:")] + access.map { "• \($0)" }).joined(separator: "\n")
        alert.icon = context.webExtension.icon(for: CGSize(width: 64, height: 64))
        alert.addButton(withTitle: String(localized: "Allow"))
        alert.addButton(withTitle: String(localized: "Don’t Allow"))
        return await present(alert, in: window ?? NSApp.keyWindow) == .alertFirstButtonReturn
    }

    static func showError(_ error: Error, title: String, in window: NSWindow?) async {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: String(localized: "OK"))
        _ = await present(alert, in: window)
    }

    /// What the permissions let an extension do, in the words Chrome uses, leaving out the ones that need no warning.
    static func describe(_ permissions: Set<WKWebExtension.Permission>,
                         patterns: Set<WKWebExtension.MatchPattern>) -> [String] {
        var lines: [String] = []
        if patterns.contains(where: { $0.matchesAllHosts || $0.matchesAllURLs }) {
            lines.append(String(localized: "Read and change all your data on all websites"))
        } else {
            let hosts = Set(patterns.compactMap(\.host)).sorted()
            if !hosts.isEmpty { lines.append(siteAccess(hosts)) }
        }
        let warnings: [(WKWebExtension.Permission, String)] = [
            (.tabs, String(localized: "Read your browsing history")),
            (.webNavigation, String(localized: "Read your browsing history")),
            (.cookies, String(localized: "Read and change cookies on the sites it can access")),
            (.declarativeNetRequest, String(localized: "Block content on any page")),
            (.declarativeNetRequestWithHostAccess, String(localized: "Block content on the sites it can access")),
            (.clipboardWrite, String(localized: "Change what you copy and paste")),
            (.nativeMessaging, String(localized: "Communicate with apps on your Mac")),
        ]
        for (permission, line) in warnings where permissions.contains(permission) && !lines.contains(line) {
            lines.append(line)
        }
        return lines
    }

    static func siteAccess(_ hosts: [String]) -> String {
        let hosts = hosts.map { $0.hasPrefix("*.") ? String($0.dropFirst(2)) : $0 }
        let named = hosts.prefix(4).joined(separator: ", ")
        if hosts.count > 4 {
            return String(localized: "Read and change your data on \(named) and \(hosts.count - 4) more")
        }
        return String(localized: "Read and change your data on \(named)")
    }

    private static func present(_ alert: NSAlert, in window: NSWindow?) async -> NSApplication.ModalResponse {
        if let window, window.isVisible {
            return await alert.beginSheetModal(for: window)
        }
        return alert.runModal()
    }
}

import AppKit
import WebKit

/// Handles what a tab's page asks of the browser: new windows, modifier-clicked links, downloads, load errors,
/// camera and microphone access, and JavaScript panels.
@MainActor
final class PageDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    weak var tab: BrowserTab?

    // WebKit supplies the page menu after adding the installed extensions' items.
    @objc(_webView:getContextMenuFromProposedMenu:forElement:userInfo:completionHandler:)
    func customizeContextMenu(_ webView: WKWebView, proposedMenu menu: NSMenu,
                              element: NSObject, userInfo: NSSecureCoding?,
                              completionHandler: (NSMenu) -> Void) {
        defer { completionHandler(menu) }

        let identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierInspectElement")
        guard let index = menu.items.firstIndex(where: { $0.identifier == identifier }),
              index < menu.numberOfItems - 1 else { return }

        let inspect = menu.items[index]
        menu.removeItem(at: index)
        if index > 0, menu.items[index - 1].isSeparatorItem,
           menu.items[index].isSeparatorItem {
            menu.removeItem(at: index)
        }
        if menu.items.last?.isSeparatorItem == false {
            menu.addItem(.separator())
        }
        menu.addItem(inspect)
    }

    func installRefreshControl(on web: WKWebView) {
        #if ATHAS_NATIVE_PULL_TO_REFRESH
        if #available(macOS 27.0, *), web.refreshController == nil {
            let refresh = NSRefreshController()
            refresh.target = self
            refresh.tintColor = .systemGray
            refresh.action = #selector(pullToRefresh)
            web.refreshController = refresh
        }
        #endif
    }

    #if ATHAS_NATIVE_PULL_TO_REFRESH
    @available(macOS 27.0, *)
    // AppKit sends the controller's internal control as the action sender.
    @objc func pullToRefresh() {
        guard let tab, let web = tab.webView, let refresh = web.refreshController else { return }
        
        guard !web.isLoading, web.fullscreenState == .notInFullscreen,
              let url = web.url, !url.isFileURL, tab.loadError == nil else {
            refresh.endRefreshing()
            return
        }
        if let host = tab.contentView.superview as? PageHostView, host.isScrolling {
            host.pendingRefresh = self
            return
        }
        tab.reload()
    }
    #endif

    /// Whether the main frame is loading an address the user opened from the browser, such as the address bar,
    /// rather than one the page navigated to on its own.
    var isLoadingFromBrowser = false

    /// WebKit reports mouse buttons as a mask, like `NSEvent.pressedMouseButtons`, not as a button number.
    private static let middleButtonMask = 1 << 2

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if navigationAction.shouldPerformDownload { return .download }
        if navigationAction.navigationType == .linkActivated,
           navigationAction.modifierFlags.contains(.command) || navigationAction.buttonNumber == Self.middleButtonMask,
           let tab, let browser = tab.browser {
            browser.openChildTab(of: tab, loading: navigationAction.request, select: false)
            return .cancel
        }
        // A pinned tab stays on its site, like Safari's.
        if navigationAction.navigationType == .linkActivated, navigationAction.targetFrame?.isMainFrame == true,
           let tab, tab.isPinned, let browser = tab.browser,
           BrowserTab.leavesSite(from: webView.url, to: navigationAction.request.url) {
            browser.openChildTab(of: tab, loading: navigationAction.request, select: true)
            return .cancel
        }
        if navigationAction.targetFrame?.isMainFrame == true, let browser = tab?.browser,
           identifyAgain(as: browser.compatibility.userAgent(for: navigationAction.request.url), for: navigationAction) {
            return .cancel
        }
        // Restored tabs can navigate before the profile has attached its filters.
        if navigationAction.targetFrame?.isMainFrame == true,
           let scheme = navigationAction.request.url?.scheme?.lowercased(),
           scheme == "https" || scheme == "http", let browser = tab?.browser {
            await browser.extensions?.waitForRegistration()
            await browser.contentBlocker.waitForInitialRules()
            guard tab?.webView === webView else { return .cancel }
        }
        return .allow
    }

    /// Switches the page's user agent when it navigates to a site told it's in another browser, or back. A request
    /// already has its user agent, so the navigation starts over with the new one. Going back or forward can't start
    /// over, and keeps the agent it has until the next load; neither can a form that posts data.
    private func identifyAgain(as userAgent: String?,
                               for navigationAction: WKNavigationAction) -> Bool {
        guard let tab else { return false }
        let current = tab.customUserAgent.flatMap { $0.isEmpty ? nil : $0 }
        guard current != userAgent else { return false }
        tab.customUserAgent = userAgent
        
        switch navigationAction.navigationType {
            case .backForward:
                return false
            case .reload:
                tab.reloadPage()
                return true
            default:
                guard (navigationAction.request.httpMethod ?? "GET") == "GET" else { return false }
                tab.loadRequest(navigationAction.request)
                return true
        }
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased()
        if !navigationResponse.canShowMIMEType || disposition?.hasPrefix("attachment") == true {
            return .download
        }
        return .allow
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        track(download, from: webView, isUserStarted: download.isUserInitiated)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        track(download, from: webView, isUserStarted: download.isUserInitiated || isLoadingFromBrowser)
        isLoadingFromBrowser = false
    }

    /// Downloads the user started with a click or from the browser go ahead. A page that starts one on its own
    /// needs the user's permission first, which is remembered for the site.
    private func track(_ download: WKDownload, from webView: WKWebView, isUserStarted: Bool) {
        guard let tab, let browser = tab.browser else { return }
        let site = webView.backForwardList.currentItem?.url.host() ?? download.originalRequest?.url?.host() ?? ""
        let permissions = browser.sitePermissions
        let confirmation: @MainActor () async -> Bool = { [weak self] in
            await permissions.decide([.downloads], on: site) {
                await self?.askToAllowDownloads(on: site, in: webView)
            }
        }
        browser.downloads.track(download, in: webView.window, confirmation: isUserStarted ? nil : confirmation)
        // A download typed into a new tab leaves no page behind, so show the new tab page again.
        if webView.backForwardList.currentItem == nil { tab.isNewTab = true }
    }

    /// `nil` when the tab closed before the user could answer.
    private func askToAllowDownloads(on site: String, in webView: WKWebView) async -> Bool? {
        let alert = NSAlert()
        alert.messageText = site.isEmpty ? String(localized: "Allow this page to download files?") : String(localized: "Allow “\(site)” to download files?")
        alert.informativeText = String(localized: "The page is trying to download a file you didn’t click. If you allow it, the site can download files until you quit Browser.")
        alert.addButton(withTitle: String(localized: "Don’t Allow"))
        alert.addButton(withTitle: String(localized: "Allow"))
        return await present(alert, in: webView).map { $0 == .alertSecondButtonReturn }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        isLoadingFromBrowser = false
        tab?.didCommitNavigation()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showLoadError(error, in: webView, isProvisional: true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showLoadError(error, in: webView, isProvisional: false)
    }

    /// A load that fails before it commits leaves the previous page in place, so the error covers it.
    private func showLoadError(_ error: Error, in webView: WKWebView, isProvisional: Bool) {
        isLoadingFromBrowser = false
        guard let tab, let loadError = PageLoadError(error, url: webView.url) else { return }
        tab.showLoadError(loadError, coversPreviousPage: isProvisional && webView.backForwardList.currentItem != nil)
    }

    /// Asks before a page uses the camera or microphone, naming the site that wants them. The answer is kept for
    /// the site, and can be changed in Settings ▸ Site Settings.
    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        let permissions: Set<SitePermissions.Permission> = switch type {
            case .camera: [.camera]
            case .microphone: [.microphone]
            case .cameraAndMicrophone: [.camera, .microphone]
            @unknown default: []
        }
        
        guard let browser = tab?.browser, !permissions.isEmpty, !origin.host.isEmpty else { return .deny }
        let site = origin.port == 0 ? origin.host : "\(origin.host):\(origin.port)"
        let topSite = frame.isMainFrame ? nil : webView.url?.host()
        let isAllowed = await browser.sitePermissions.decide(permissions, on: "\(origin.protocol)://\(site)") {
            [weak self] in
            await self?.askForMediaCapture(permissions, site: site, embeddedIn: topSite, in: webView)
        }
        
        return isAllowed ? .grant : .deny
    }

    private func askForMediaCapture(_ permissions: Set<SitePermissions.Permission>, site: String,
                                    embeddedIn topSite: String?, in webView: WKWebView) async -> Bool? {
        let alert = NSAlert()
        if permissions.contains(.camera) && permissions.contains(.microphone) {
            alert.messageText = String(localized: "Allow “\(site)” to use your camera and microphone?")
        } else if permissions.contains(.camera) {
            alert.messageText = String(localized: "Allow “\(site)” to use your camera?")
        } else {
            alert.messageText = String(localized: "Allow “\(site)” to use your microphone?")
        }
        if let topSite, topSite != site {
            alert.informativeText = String(localized: "It’s part of a page on “\(topSite)”.")
        }
        alert.addButton(withTitle: String(localized: "Don’t Allow"))
        alert.addButton(withTitle: String(localized: "Allow"))
        
        return await present(alert, in: webView).map { $0 == .alertSecondButtonReturn }
    }

    /// Opens pop-ups and `target="_blank"` links as tabs. WebKit loads the page into the returned
    /// web view, which must use the configuration it provides so `window.opener` keeps working.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let tab, let browser = tab.browser else { return nil }
        return browser.openChildTab(of: tab, configuration: configuration, select: true).webView
    }

    /// Reloads the page being viewed when its web process crashes or is killed. A background page waits
    /// suspended, and loads again when it's selected.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let tab else { return }
        
        // A page that crashes again right away would crash in a loop, so it shows an error instead.
        if tab.recordCrash() {
            let url = webView.url ?? tab.url
            tab.showLoadError(PageLoadError(kind: .crashed, url: url), coversPreviousPage: false)
            return
        }
        
        if tab.browser?.activeTabID == tab.id {
            tab.reloadPage()
        } else {
            tab.suspend()
        }
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let tab else { return }
        tab.browser?.closeTab(tab.id)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        let alert = makeAlert(message: message)
        alert.addButton(withTitle: String(localized: "OK"))
        _ = await present(alert, in: webView)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        let alert = makeAlert(message: message)
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        
        return await present(alert, in: webView) == .alertFirstButtonReturn
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        let alert = makeAlert(message: prompt)
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        
        return await present(alert, in: webView) == .alertFirstButtonReturn ? field.stringValue : nil
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        let response = if let window = webView.window {
            await panel.beginSheetModal(for: window)
        } else {
            panel.runModal()
        }
        return response == .OK ? panel.urls : nil
    }

    private func makeAlert(message: String) -> NSAlert {
        let alert = NSAlert()
        alert.informativeText = message
        return alert
    }

    private func present(_ alert: NSAlert, in webView: WKWebView) async -> NSApplication.ModalResponse? {
        await tab?.present(alert, in: webView)
    }
}

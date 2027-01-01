import AppKit
import Observation
import SwiftUI
import WebKit

@MainActor
@Observable
final class BrowserTab: Identifiable {
    let id = UUID()
    /// The page's web view, or `nil` while the tab is suspended to free its memory.
    private(set) var webView: WKWebView?
    /// Hosts the web view, and the Web Inspector when it's docked, so both move together between windows and tabs.
    let contentView = NSView()
    var fullscreenViewportRepairs: Int {
        (contentView.subviews.first as? PageHostingView)?.viewportRepairs ?? 0
    }
    var isNewTab = true { didSet { if !isNewTab { isHistory = false } } }
    var isHistory = false
    /// Pinned tabs stay first in the window, show only their icon, and open links to other sites in new tabs.
    var isPinned = false {
        didSet {
            if isPinned != oldValue { browser?.extensions?.tabDidChange(self, .pinned) }
        }
    }
    /// The tab as extensions see it.
    @ObservationIgnored let extensionTab = WebExtensionTab()
    /// The tab whose page opened this one, so its links and pop-ups open next to each other.
    @ObservationIgnored var openerID: UUID?
    /// Whether another page's script opened this one, and can still reach it through `window.opener`.
    @ObservationIgnored var isPopUp = false
    @ObservationIgnored weak var browser: BrowserModel?
    /// When the tab was last selected, so the least recently used tabs are suspended first.
    @ObservationIgnored var lastActive = ContinuousClock.now
    var favicon: Image?
    var thumbnail: Image?

    private(set) var url: URL?
    private(set) var pageTitle = ""
    private(set) var isLoading = false
    private var webPage: WebPage?
    private var lastEstimatedProgress = 0.0

    var estimatedProgress: Double {
        webPage?.estimatedProgress ?? lastEstimatedProgress
    }
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private var lastHasOnlySecureContent = false

    var hasOnlySecureContent: Bool {
        webPage?.hasOnlySecureContent ?? lastHasOnlySecureContent
    }
    private(set) var backList: [WKBackForwardListItem] = []
    private(set) var forwardList: [WKBackForwardListItem] = []
    /// Why the page couldn't load, shown in place of it until another page loads.
    private(set) var loadError: PageLoadError?
    /// Whether the failed load left the previous page behind the error, so going back shows that page.
    @ObservationIgnored private var loadErrorCoversPreviousPage = false
    private(set) var pageZoom = 1.0

    /// Whether the page has a password field, so saved passwords for its site can be offered.
    var hasPasswordFields = false

    /// The page last added to history, so its title follows the page's and a reload isn't another visit.
    @ObservationIgnored private var historyVisit: (id: UUID?, url: URL)?

    @ObservationIgnored private let pageDelegate = PageDelegate()
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var faviconTask: Task<Void, Never>?
    /// The history and scroll position a suspended tab brings back when it's restored.
    @ObservationIgnored private var suspendedState: Any?
    private var pendingRegistration: Task<Void, Never>?
    @ObservationIgnored private var pendingRequest: URLRequest?
    private var faviconHost: String?
    /// Panels the page is waiting to show until the tab is selected.
    @ObservationIgnored private var selectionWaiters: [CheckedContinuation<Bool, Never>] = []

    /// Pass the configuration WebKit provides when a page opens a window, so the new page keeps its opener.
    init(configuration: WKWebViewConfiguration = BrowserTab.makeConfiguration(), suppliedByWebKit: Bool = false) {
        pageDelegate.tab = self
        extensionTab.tab = self
        install(configuration, suppliedByWebKit: suppliedByWebKit)
    }

    /// A suspended tab for a page's saved history, such as a duplicated or reopened tab, which loads when it's selected.
    init(url: URL?, title: String, interactionState: Any?) {
        isNewTab = false
        self.url = url
        pageTitle = title
        suspendedState = interactionState
        favicon = FaviconStore.cachedIcon(for: url)
        faviconHost = url?.host()
        if favicon == nil { loadStoredFavicon(for: url) }
        // The page is already in history, so loading it again on restore isn't another visit.
        historyVisit = url.map { (nil, $0) }
        pageDelegate.tab = self
        extensionTab.tab = self
    }

    var isSuspended: Bool {
        webView == nil && pendingRegistration == nil
    }

    /// The tab's history and scroll position, whether or not it's suspended.
    var interactionState: Any? {
        webView?.interactionState ?? suspendedState
    }

    // WebKit-created popups and extension pages require the exact configuration
    // supplied by WebKit, including opener and extension-specific state.
    private func install(_ configuration: WKWebViewConfiguration, suppliedByWebKit: Bool,
                         isRestoring: Bool = false) {
        let webView: WKWebView
        if !suppliedByWebKit, let host = HostedWebPage.make(configuration) {
            webPage = host.page
            webView = host.view
            host.root.frame = contentView.bounds
            contentView.addSubview(host.root)
        } else {
            webView = WKWebView(frame: contentView.bounds, configuration: configuration)
            webView.autoresizingMask = [.width, .height]
            contentView.addSubview(webView)
        }
        webView.isInspectable = true
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.allowsLinkPreview = true
        webView.navigationDelegate = pageDelegate
        webView.uiDelegate = pageDelegate
        if webPage == nil { pageDelegate.installRefreshControl(on: webView) }
        self.webView = webView

        let options: NSKeyValueObservingOptions = isRestoring ? [] : .initial
        observe(webView, \.url, options) { tab, webView in
            tab.url = tab.loadError?.url ?? webView.url
            tab.browser?.extensions?.tabDidChange(tab, .URL)
            tab.browser?.onTabsChange?()
            // Same-document navigations don't load, but can still change the icon and add to history.
            if !webView.isLoading {
                tab.updateFavicon()
                tab.recordVisit()
            }
        }
        observe(webView, \.title, options) { tab, webView in
            tab.pageTitle = webView.title ?? ""
            tab.updateVisitTitle()
            tab.browser?.extensions?.tabDidChange(tab, .title)
        }
        observe(webView, \.isLoading, options) { tab, webView in
            let didFinish = tab.isLoading && !webView.isLoading
            tab.isLoading = webView.isLoading
            tab.browser?.extensions?.tabDidChange(tab, .loading)
            if didFinish {
                #if ATHAS_NATIVE_PULL_TO_REFRESH
                if #available(macOS 27.0, *), let refresh = webView.refreshController, refresh.isRefreshing {
                    refresh.endRefreshing()
                }
                #endif
                tab.updateFavicon()
            }
        }
        if webPage == nil {
            observe(webView, \.estimatedProgress, options) { $0.lastEstimatedProgress = $1.estimatedProgress }
            observe(webView, \.hasOnlySecureContent, options) { $0.lastHasOnlySecureContent = $1.hasOnlySecureContent }
        }
        observe(webView, \.canGoBack, options) { $0.canGoBack = $1.canGoBack }
        observe(webView, \.canGoForward, options) { $0.canGoForward = $1.canGoForward }
        // The SwiftUI adapter and WebKit restore the hosted view and its constraints
        // together. Only the standalone view needs the detached-view fallback.
        if webPage == nil {
            observe(webView, \.fullscreenState, []) { tab, webView in
                guard webView.fullscreenState == .notInFullscreen else { return }
                DispatchQueue.main.async { [weak tab, weak webView] in
                    guard let tab, let webView, tab.webView === webView,
                          webView.fullscreenState == .notInFullscreen,
                          webView.superview == nil else { return }
                    webView.frame = tab.contentView.bounds
                    webView.autoresizingMask = [.width, .height]
                    tab.contentView.addSubview(webView)
                }
            }
        }
    }

    /// Releases the web view, and with it the page's memory, keeping what the tab strip shows and the state to restore.
    func suspend() {
        guard let webView, !isNewTab else { return }
        suspendedState = webView.interactionState
        releasePage()
    }

    /// Stops the page even if WebKit or a pending async operation still retains the web view.
    func releasePage() {
        stopWaitingForSelection()
        faviconTask?.cancel()
        pendingRegistration?.cancel()
        pendingRegistration = nil
        pendingRequest = nil
        guard let webView else { return }

        observations.forEach { $0.invalidate() }
        observations.removeAll()
        // AppKit can resize the detached bar during delayed NSTextFinder teardown.
        if let container = webView.superview as? NSTextFinderBarContainer,
           let bar = container.findBarView {
            performFind(.hideFindInterface)
            bar.translatesAutoresizingMaskIntoConstraints = true
        }
        lastEstimatedProgress = estimatedProgress
        lastHasOnlySecureContent = hasOnlySecureContent
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        webView.closeAllMediaPresentations(completionHandler: nil)
        stopLoading()
        webView.isInspectable = false
        webView.removeFromSuperview()
        contentView.subviews.removeAll()
        webPage = nil
        self.webView = nil
        isLoading = false
    }

    /// Recreates a suspended tab's web view with its history and scroll position, or loads its address.
    /// A pop-up gets a fresh configuration too, since its tie to the opener can't be restored.
    func restore() {
        guard isSuspended else { return }
        // WebKit looks up the cached DNR list when a new content controller joins.
        // Waiting only at navigation policy time misses that lookup on the first tab.
        if let extensions = browser?.extensions, extensions.isRegistering {
            pendingRegistration = Task { [weak self] in
                await extensions.waitForRegistration()
                guard let self, !Task.isCancelled else { return }
                pendingRegistration = nil
                restore()
            }
            return
        }
        let extensionConfiguration = url.flatMap { browser?.extensions?.pageConfiguration(for: $0) }
        let configuration = extensionConfiguration ?? browser?.makeConfiguration() ?? Self.makeConfiguration()
        install(configuration, suppliedByWebKit: extensionConfiguration != nil, isRestoring: true)
        guard let webView else { return }
        customUserAgent = browser?.compatibility.userAgent(for: url)
        if let request = pendingRequest {
            pendingRequest = nil
            loadRequest(request)
        } else if let suspendedState {
            webView.interactionState = suspendedState
        } else if let url {
            load(url, in: webView)
        }
        suspendedState = nil
    }

    /// Whether suspending would lose nothing the page is doing: loading, showing an error or waiting to show a panel,
    /// using the camera or microphone, or being inspected. Pages with unsaved form input aren't detected, since WebKit
    /// has no cheap way to ask; their history still restores.
    var canSuspend: Bool {
        guard let webView, !isNewTab, !isLoading, loadError == nil, selectionWaiters.isEmpty else { return false }
        if WebInspector.isOpen(for: webView) { return false }
        return webView.cameraCaptureState == .none && webView.microphoneCaptureState == .none
    }

    /// Waits until the tab is selected, so a background page's panel can't take over the window.
    /// Returns `false` if the tab is closed or suspended first.
    func waitUntilSelected() async -> Bool {
        guard let browser else { return false }
        if browser.activeTabID == id { return true }
        return await withCheckedContinuation { selectionWaiters.append($0) }
    }

    /// Shows a panel as a sheet on the page's window. A background tab's panel waits until the tab is selected,
    /// so a page can't take over the window, and is dismissed if the tab closes first.
    func present(_ alert: NSAlert, in webView: WKWebView? = nil) async -> NSApplication.ModalResponse? {
        guard let webView = webView ?? self.webView, await waitUntilSelected() else { return nil }
        // The selected tab's page joins the window on SwiftUI's next update.
        for _ in 0..<20 where webView.window == nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
        guard let window = webView.window else { return nil }
        return await alert.beginSheetModal(for: window)
    }

    func didBecomeSelected() {
        resumeSelectionWaiters(true)
    }

    func stopWaitingForSelection() {
        resumeSelectionWaiters(false)
    }

    private func resumeSelectionWaiters(_ isSelected: Bool) {
        let waiters = selectionWaiters
        selectionWaiters = []
        waiters.forEach { $0.resume(returning: isSelected) }
    }

    /// WebKit only answers this asynchronously, so it's checked separately from `canSuspend`.
    func isPlayingMedia() async -> Bool {
        await webView?.requestMediaPlaybackState() == .playing
    }

    static func makeConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        let safariURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari")
        let safariVersion = safariURL.flatMap { Bundle(url: $0)?
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }
            ?? "\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion).0"
        configuration.applicationNameForUserAgent = "Version/\(safariVersion) Safari/605.1.15"
        configuration.preferences.isElementFullscreenEnabled = true
        // macOS WebKit exposes this preference only through its private Cocoa API.
        let pictureInPictureSetter = NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")
        if configuration.preferences.responds(to: pictureInPictureSetter) {
            configuration.preferences.setValue(true, forKey: "allowsPictureInPictureMediaPlayback")
        }
        configuration.preferences.isTextInteractionEnabled = true
        if UserDefaults.standard.bool(forKey: PlaybackPreferences.blocksVideoAutoplayKey) {
            configuration.mediaTypesRequiringUserActionForPlayback = .video
        }
        WebAuthnShim.install(in: configuration.userContentController, isEntitled: Passkeys.shared.isEntitled)
        WebInspector.enableDeveloperExtras(in: configuration)
        return configuration
    }

    /// Mirrors a KVO-observable web view property into observable state.
    private func observe<Value>(_ webView: WKWebView, _ keyPath: KeyPath<WKWebView, Value>,
                                _ options: NSKeyValueObservingOptions,
                                update: @escaping @MainActor (BrowserTab, WKWebView) -> Void) {
        observations.append(webView.observe(keyPath, options: options) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                update(self, webView)
                self.updateHistory()
            }
        })
    }

    /// The back-forward list has no KVO of its own, but every change to it also changes one of the observed properties.
    private func updateHistory() {
        guard let list = webView?.backForwardList else { return }
        if backList != list.backList { backList = list.backList }
        if forwardList != list.forwardList { forwardList = list.forwardList }
    }

    var title: String {
        if isHistory { return String(localized: "History") }
        if !pageTitle.isEmpty { return pageTitle }
        return url?.host() ?? String(localized: "New Tab")
    }

    var host: String? {
        url?.host()
    }

    /// The part of a host that names its site, so `mail.example.com` and `example.com` are the same site. Without a
    /// list of public suffixes, a short second-level label before a country code, like `co.uk`, counts as a suffix.
    nonisolated static func site(of host: String) -> String {
        let host = host.lowercased()
        let labels = host.split(separator: ".")
        guard labels.count > 2, !host.allSatisfy({ $0.isNumber || $0 == "." }) else { return host }
        let isCountrySuffix = labels[labels.count - 1].count == 2 && labels[labels.count - 2].count <= 3
        return labels.suffix(isCountrySuffix ? 3 : 2).joined(separator: ".")
    }

    /// Whether a link leaves the site the page is on, for pinned tabs, which open such links in a new tab.
    nonisolated static func leavesSite(from current: URL?, to destination: URL?) -> Bool {
        guard let currentHost = current?.host(), let destinationHost = destination?.host(),
              ["http", "https"].contains(destination?.scheme?.lowercased() ?? "") else { return false }
        return site(of: currentHost) != site(of: destinationHost)
    }

    var isSecure: Bool {
        url?.scheme == "https" && hasOnlySecureContent && loadError == nil
    }

    /// Going back from an error that covers the previous page shows that page, which is still the current history item.
    var canNavigateBack: Bool {
        canGoBack || (loadError != nil && loadErrorCoversPreviousPage)
    }

    func load(_ url: URL) {
        isNewTab = false
        restore()
        pageDelegate.isLoadingFromBrowser = true
        if pendingRegistration != nil {
            suspendedState = nil
            pendingRequest = nil
            self.url = url
        } else if let webView {
            load(url, in: webView)
        }
    }

    /// Records a crash of the page's web process, and tells whether it crashed again soon after the last one, in which
    /// case reloading would likely crash it again.
    func recordCrash(at time: ContinuousClock.Instant = .now) -> Bool {
        recentCrashes = recentCrashes.filter { time - $0 < .seconds(30) } + [time]
        return recentCrashes.count > 1
    }

    @ObservationIgnored private var recentCrashes: [ContinuousClock.Instant] = []

    /// A local file, such as an HTML file opened from the Finder, may only read itself.
    private func load(_ url: URL, in webView: WKWebView) {
        // A site told it's in another browser is told so from the first request.
        customUserAgent = browser?.compatibility.userAgent(for: url)
        if url.isFileURL {
            webView.loadFileURL(url, allowingReadAccessTo: url)
        } else {
            loadRequest(URLRequest(url: url))
        }
    }

    func loadRequest(_ request: URLRequest) {
        if pendingRegistration != nil {
            pendingRequest = request
            url = request.url
        } else if let webPage {
            webPage.load(request)
        } else {
            webView?.load(request)
        }
    }

    func reload() {
        if loadError != nil {
            retry()
        } else if webView != nil {
            pageDelegate.isLoadingFromBrowser = true
            reloadPage()
        } else {
            restore()
        }
    }

    func reloadPage(fromOrigin: Bool = false) {
        if let webPage {
            webPage.reload(fromOrigin: fromOrigin)
        } else if fromOrigin {
            webView?.reloadFromOrigin()
        } else {
            webView?.reload()
        }
    }

    func stopLoading() {
        if let webPage {
            webPage.stopLoading()
        } else {
            webView?.stopLoading()
        }
    }

    var customUserAgent: String? {
        get {
            if let webPage { return webPage.customUserAgent }
            return webView?.customUserAgent
        }
        set {
            if let webPage {
                webPage.customUserAgent = newValue
            } else {
                webView?.customUserAgent = newValue
            }
        }
    }

    func goBack() {
        if loadError != nil, loadErrorCoversPreviousPage {
            clearLoadError()
        } else if let webPage {
            if let item = webPage.backForwardList.backList.last {
                webPage.load(item)
            }
        } else {
            webView?.goBack()
        }
    }

    func goForward() {
        if let webPage {
            if let item = webPage.backForwardList.forwardList.first {
                webPage.load(item)
            }
        } else {
            webView?.goForward()
        }
    }

    /// A page has started to show in the tab: it gets its site's zoom, and joins history.
    func didCommitNavigation() {
        clearLoadError()
        hasPasswordFields = false
        applyZoom()
        recordVisit()
    }

    /// Adds the page shown to history, unless it's the same page as before, ignoring the part after `#`.
    /// Only committed web pages count, so error pages and pop-ups that never loaded are left out.
    private func recordVisit() {
        guard let webView, let url = webView.url, loadError == nil,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              webView.backForwardList.currentItem?.url == url,
              historyVisit.map({ Self.withoutFragment($0.url) != Self.withoutFragment(url) }) ?? true else { return }
        historyVisit = (browser?.history?.recordVisit(to: url, title: webView.title ?? ""), url)
    }

    private func updateVisitTitle() {
        guard let historyVisit, let id = historyVisit.id, url == historyVisit.url, !pageTitle.isEmpty else { return }
        browser?.history?.updateTitle(of: id, to: pageTitle)
    }

    private static func withoutFragment(_ url: URL) -> URL {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return components?.url ?? url
    }

    // MARK: Zoom

    private func applyZoom() {
        let level = browser?.zoomLevels.level(for: host) ?? 1
        pageZoom = level
        if let webView, webView.pageZoom != level { webView.pageZoom = level }
    }

    /// Zooms the page, and remembers the level for its site.
    func setZoom(_ level: Double) {
        guard let webView else { return }
        webView.pageZoom = level
        pageZoom = level
        browser?.zoomLevels.setLevel(level, for: host)
    }

    func performFind(_ action: NSTextFinder.Action) {
        // SwiftUI can replace the adapter when it attaches to a window.
        guard let findResponder = webView?.superview,
              findResponder.responds(to: #selector(NSTextView.performFindPanelAction(_:))) else { return }
        let item = NSMenuItem()
        item.tag = action.rawValue
        NSApp.sendAction(#selector(NSTextView.performFindPanelAction(_:)), to: findResponder, from: item)
    }

    /// Gives the page keyboard focus.
    func focusPage() {
        guard let webView, let window = webView.window else { return }
        window.makeFirstResponder(webView)
    }

    func showLoadError(_ error: PageLoadError, coversPreviousPage: Bool) {
        loadError = error
        loadErrorCoversPreviousPage = coversPreviousPage
        url = error.url ?? url
    }

    func clearLoadError() {
        guard loadError != nil else { return }
        loadError = nil
        loadErrorCoversPreviousPage = false
        url = webView?.url
    }

    /// Loads the address that failed again, keeping the error up until a page loads.
    func retry() {
        guard webView != nil else { return }
        pageDelegate.isLoadingFromBrowser = true
        if let url = loadError?.url {
            loadRequest(URLRequest(url: url))
        } else {
            reloadPage()
        }
    }

    /// Captures the visible page for hover cards. Only a web view that's on screen has anything to capture.
    func captureThumbnail(afterScreenUpdates: Bool = true) {
        guard !isNewTab, let webView, webView.window != nil,
              webView.fullscreenState == .notInFullscreen,
              webView.bounds.width > 0, webView.bounds.height > 0 else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.bounds
        configuration.snapshotWidth = TabHoverCard.defaultWidth as NSNumber
        configuration.afterScreenUpdates = afterScreenUpdates
        webView.takeSnapshot(with: configuration) { [weak self, weak webView] image, _ in
            guard let self, let webView, self.webView === webView, let image else { return }
            self.thumbnail = Image(nsImage: image)
        }
    }

    /// Reads the icon from the loaded page, showing the host's last known icon until then.
    /// Shows the icon saved for the site while the page's own icon loads or the tab sleeps. A sleeping
    /// tab whose site has no saved icon fetches it the way a bookmark does, except in a private window.
    private func loadStoredFavicon(for url: URL?) {
        guard let url, let host = url.host(), url.scheme == "http" || url.scheme == "https" else { return }
        Task { [weak self] in
            var icon = await FaviconStore.storedIcon(for: url)
            if icon == nil, let self, self.isSuspended, !(self.browser?.isPrivate ?? false) {
                icon = await FaviconStore.icon(for: url)
            }
            guard let icon, let self, self.favicon == nil, self.faviconHost == host else { return }
            self.favicon = icon
        }
    }

    private func updateFavicon() {
        faviconTask?.cancel()
        guard let url, let host = url.host(), url.scheme == "http" || url.scheme == "https" else {
            favicon = nil
            faviconHost = nil
            return
        }
        if faviconHost != host {
            faviconHost = host
            favicon = FaviconStore.cachedIcon(for: url)
            if favicon == nil { loadStoredFavicon(for: url) }
        }
        faviconTask = Task { [weak self] in
            // Pages often set their icon from script just after loading or changing their URL.
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled, let webView, !webView.isLoading, webView.url == url else { return }
            let candidates = await FaviconStore.candidates(in: webView)
            guard let icon = await FaviconStore.icon(forPage: url, candidates: candidates,
                                                     remember: !(browser?.isPrivate ?? false)),
                  !Task.isCancelled, self.url == url else { return }
            favicon = icon
        }
    }
}

struct PageHost: NSViewRepresentable {
    let content: NSView

    func makeNSView(context: Context) -> PageHostView {
        PageHostView()
    }

    func updateNSView(_ view: PageHostView, context: Context) {
        view.show(content)
    }
}

final class PageHostView: NSView {
    private var monitor: Any?
    private(set) var isScrolling = false
    weak var pendingRefresh: PageDelegate?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        #if ATHAS_NATIVE_PULL_TO_REFRESH
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        finishScroll(cancelled: true)
        guard #available(macOS 27.0, *), window != nil else { return }
        // AppKit can fire the action before release. Observe only the phase,
        // leaving distance, indicator and rubber banding entirely to WebKit.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window, event.momentumPhase.isEmpty else { return }
                if event.phase.contains(.began) {
                    self.finishScroll(cancelled: true)
                    self.isScrolling = self.bounds.contains(self.convert(event.locationInWindow, from: nil))
                } else if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                    self.finishScroll(cancelled: event.phase.contains(.cancelled))
                }
            }
            return event
        }
        #endif
    }

    private func finishScroll(cancelled: Bool) {
        isScrolling = false
        let delegate = pendingRefresh
        pendingRefresh = nil
        #if ATHAS_NATIVE_PULL_TO_REFRESH
        if #available(macOS 27.0, *), let delegate {
            if cancelled { delegate.tab?.webView?.refreshController?.endRefreshing() }
            else { delegate.pullToRefresh() }
        }
        #endif
    }

    func show(_ content: NSView) {
        guard content.superview !== self else { return }
        finishScroll(cancelled: true)
        subviews.forEach { $0.removeFromSuperview() }
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }
}

enum PlaybackPreferences {
    // Preserve the existing autoplay toggle when expanding it to all sites.
    static let blocksVideoAutoplayKey = "blocksYouTubeAutoplay"
}

/// Each tab keeps its own SwiftUI host so switching tabs preserves the page and its navigator.
private struct HostedWebPage: View {
    let page: WebPage
    @State private var searching = false

    var body: some View {
        WebView(page)
            .webViewBackForwardNavigationGestures(.enabled)
            .webViewMagnificationGestures(.enabled)
            .webViewElementFullscreenBehavior(.enabled)
            .findNavigator(isPresented: $searching)
    }

    @MainActor
    static func make(_ source: WKWebViewConfiguration) -> (root: NSView, view: WKWebView, page: WebPage)? {
        var config = WebPage.Configuration()
        config.websiteDataStore = source.websiteDataStore
        config.userContentController = source.userContentController
        config.webExtensionController = source.webExtensionController
        config.applicationNameForUserAgent = source.applicationNameForUserAgent
        let page = WebPage(configuration: config)
        let root = PageHostingView(rootView: HostedWebPage(page: page))
        root.sizingOptions = []
        root.autoresizingMask = [.width, .height]
        root.layoutSubtreeIfNeeded()

        // SwiftUI does not expose the backing view. Reuse it for WKDownload,
        // extension tabs and interactionState. Fall back if the hierarchy changes.
        func backingView(_ view: NSView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            for child in view.subviews {
                if let web = backingView(child) { return web }
            }
            return nil
        }
        guard let web = backingView(root), let responder = web.superview,
              responder.responds(to: #selector(NSTextView.performFindPanelAction(_:))) else { return nil }
        root.web = web
        root.adapter = responder
        root.observeFullscreen(of: web)
        web.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(root, selector: #selector(PageHostingView.pageResized),
                                               name: NSView.frameDidChangeNotification, object: web)
        let preferences = web.configuration.preferences
        if source.mediaTypesRequiringUserActionForPlayback.contains(.video) {
            guard preferences.responds(to: NSSelectorFromString("_setRequiresUserGestureForVideoPlayback:")) else { return nil }
            preferences.setValue(true, forKey: "requiresUserGestureForVideoPlayback")
        }
        if preferences.responds(to: NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")) {
            preferences.setValue(true, forKey: "allowsPictureInPictureMediaPlayback")
        }
        WebInspector.enableDeveloperExtras(in: web.configuration)
        return (root, web, page)
    }
}

private final class PageHostingView: NSHostingView<HostedWebPage> {
    weak var web: WKWebView?
    weak var adapter: NSView?

    private var fullscreenObservation: NSKeyValueObservation?
    private var inlineConstraints: [NSLayoutConstraint] = []
    private weak var inlineInspector: NSView?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey),
                                                   name: NSWindow.didBecomeKeyNotification, object: window)
        }
    }

    @objc private func windowBecameKey() {
        scheduleReattachment()
    }

    private func scheduleReattachment() {
        // Let WebKit finish detaching from its temporary window first.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self] in
            self?.reattachAfterFullscreen()
        }
    }

    func observeFullscreen(of web: WKWebView) {
        fullscreenObservation = web.observe(\.fullscreenState) { [weak self] web, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                
                switch web.fullscreenState {
                    case .enteringFullscreen:
                        self.viewportRepairs = 0
                        if let adapter = self.adapter, web.superview === adapter {
                            let constraints = adapter.constraints.filter { $0.firstItem === web || $0.secondItem === web }
                            if !constraints.isEmpty { self.inlineConstraints = constraints }
                        } else {
                            self.prepareFullscreenLayout(web)
                        }
                    case .inFullscreen:
                        self.scheduleViewportRepair()
                    case .notInFullscreen:
                        self.endFullscreenLayout()
                        self.scheduleReattachment()
                    default:
                        self.endFullscreenLayout()
                }
            }
        }
    }

    private weak var pendingClip: NSView?
    private var usingFullscreenAutoresizing = false

    private func prepareFullscreenLayout(_ web: WKWebView) {
        guard let fullscreenWindow = web.window, fullscreenWindow !== window,
              let clip = web.superview, !clip.isDescendant(of: self) else { return }
        // WebKit moves the page out of SwiftUI's constrained adapter into a
        // frame-based clip. Preserve its frame before the animation lays it out,
        // or Auto Layout can keep collapsing the page to zero on every pass.
        if !web.translatesAutoresizingMaskIntoConstraints {
            web.translatesAutoresizingMaskIntoConstraints = true
            usingFullscreenAutoresizing = true
        }
        guard pendingClip !== clip else { return }
        if let pendingClip {
            NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: pendingClip)
        }
        pendingClip = clip
        clip.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(pageResized),
                                               name: NSView.frameDidChangeNotification, object: clip)
    }

    private func endFullscreenLayout() {
        if usingFullscreenAutoresizing {
            web?.translatesAutoresizingMaskIntoConstraints = false
            usingFullscreenAutoresizing = false
        }
        guard let pendingClip else { return }
        NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: pendingClip)
        self.pendingClip = nil
    }

    private var viewportRepairPending = false
    private(set) var viewportRepairs = 0

    private func scheduleViewportRepair() {
        guard !viewportRepairPending else { return }
        viewportRepairPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.restoreFullscreenViewport()
            self.viewportRepairPending = false
        }
    }

    private func restoreFullscreenViewport() {
        guard let web, web.fullscreenState == .inFullscreen else { return }
        // The transfer can also finish after the entering notification.
        prepareFullscreenLayout(web)
        guard let clip = pendingClip, web.superview === clip,
              !clip.bounds.isEmpty, web.frame != clip.bounds else { return }
        // The dock can stay in the original adapter while WebKit continues to
        // reserve its space. Expanding the page on every resize fights WebKit.
        if !web.bounds.isEmpty {
            if let adapter, inlineInspector?.superview === adapter { return }
            if WebInspector.dockedView(for: web) != nil { return }
        }
        viewportRepairs += 1
        web.frame = clip.bounds
    }

    private func reattachAfterFullscreen() {
        guard let web, let adapter, adapter.isDescendant(of: self), adapter.window != nil,
              web.fullscreenState == .notInFullscreen, web.superview == nil else { return }
        web.frame = adapter.bounds
        adapter.addSubview(web, positioned: .below, relativeTo: nil)
        if inlineConstraints.isEmpty {
            web.translatesAutoresizingMaskIntoConstraints = false
            inlineConstraints = [
                web.leadingAnchor.constraint(equalTo: adapter.leadingAnchor),
                web.topAnchor.constraint(equalTo: adapter.topAnchor),
                web.widthAnchor.constraint(equalTo: adapter.widthAnchor),
                web.heightAnchor.constraint(equalTo: adapter.heightAnchor)
            ]
        }
        NSLayoutConstraint.activate(inlineConstraints)
        pageResized()
    }

    // WebKit sizes its dock directly. Reserve the same space in SwiftUI's constraints
    // so a subsequent layout pass does not expand the page over the Inspector.
    private var inspectorInsets: [NSLayoutConstraint: (original: CGFloat, applied: CGFloat)] = [:]

    @objc func pageResized() {
        if let web, web.fullscreenState == .inFullscreen {
            scheduleViewportRepair()
            return
        }
        guard let web, let parent = web.superview, parent.isDescendant(of: self),
              parent is NSTextFinderBarContainer else { return }
        adapter = parent
        let dock = WebInspector.dockedView(for: web)
        inlineInspector = dock
        guard dock != nil || !inspectorInsets.isEmpty else { return }

        // WebKit's autoresizing mask identifies the dock side even while the
        // parent and the dock are temporarily different widths during resizing.
        let isBottom = dock?.autoresizingMask.contains(.width) == true
        let isLeft = dock?.autoresizingMask.contains(.maxXMargin) == true
        let bottom = isBottom ? dock?.frame.height ?? 0 : 0
        let side = isBottom ? 0 : dock?.frame.width ?? 0

        let previous = inspectorInsets
        inspectorInsets.removeAll(keepingCapacity: true)
        for edge in parent.constraints where edge.firstItem === web && edge.secondItem === parent {
            let inset: CGFloat
            switch edge.firstAttribute {
            case .width: inset = -side
            case .leading, .left: inset = isLeft ? side : 0
            case .bottom, .height: inset = -bottom
            default: continue
            }
            let old = previous[edge]
            // The adapter can rewrite its own constant when showing or hiding
            // its find bar. Apply the inset to that new baseline when it does.
            let original = old?.applied == edge.constant ? old?.original ?? edge.constant : edge.constant
            let applied = original + inset
            if inset != 0 { inspectorInsets[edge] = (original, applied) }
            if edge.constant != applied { edge.constant = applied }
        }
        for (edge, value) in previous where !parent.constraints.contains(edge) && edge.constant == value.applied {
            edge.constant = value.original
        }
    }

    private let findBackground = NSView()

    override func layout() {
        pageResized()
        super.layout()
        // SwiftUI can clear the backing view's refresh controller during layout.
        if let web, let delegate = web.uiDelegate as? PageDelegate {
            delegate.installRefreshControl(on: web)
        }
        pageResized()
        guard let adapter, web?.superview === adapter,
              let container = adapter as? NSTextFinderBarContainer, container.isFindBarVisible,
              let bar = container.findBarView, bar.superview === adapter else {
            findBackground.removeFromSuperview()
            return
        }
        if findBackground.superview !== adapter {
            findBackground.wantsLayer = true
            findBackground.layer?.backgroundColor = NSColor.white.cgColor
            adapter.addSubview(findBackground, positioned: .below, relativeTo: bar)
        }
        findBackground.frame = NSRect(x: 0, y: bar.frame.minY, width: adapter.bounds.width, height: bar.frame.height)
        let edges = adapter.constraints.filter {
            $0.firstItem === bar && $0.secondItem === adapter &&
            $0.firstAttribute == $0.secondAttribute &&
            [.leading, .width, .trailing].contains($0.firstAttribute)
        }
        guard edges.count == 3 else { return }
        let inset = max(0, (adapter.bounds.width - 960) / 2)
        for edge in edges {
            let value = edge.firstAttribute == .width ? -2 * inset : (edge.firstAttribute == .leading ? inset : -inset)
            if edge.constant != value { edge.constant = value }
        }
    }
}

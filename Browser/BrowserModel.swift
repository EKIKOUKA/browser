import OSLog
import AppKit
import Foundation
import Observation
import WebKit

@MainActor
@Observable
final class BrowserModel {
    /// The profile whose data the window uses, or `nil` for a private window.
    let profileID: UUID?
    /// The profile whose window opened a private window, which lends it its bookmarks and tracker blocking.
    let openerProfileID: UUID?
    let downloads: DownloadManager
    let bookmarks: BookmarkStore
    let contentBlocker: ContentBlocker
    let sitePermissions: SitePermissions
    /// `nil` for a window whose pages aren't remembered.
    let history: HistoryStore?
    let zoomLevels: ZoomStore
    /// The browser each site is told it's in. A private window uses its opener's choices without changing them.
    let compatibility: SiteCompatibility
    /// Shared by the window's tabs. A private window's keeps its cookies and site data in memory, apart from
    /// other windows, until the window closes.
    let websiteDataStore: WKWebsiteDataStore
    /// Offers to save sign-ins and fills them in. `nil` for a window whose pages aren't remembered.
    let passwords: PasswordManager?
    /// The profile's extensions, which a private window doesn't run.
    let extensions: WebExtensionStore?
    /// The window as extensions see it.
    @ObservationIgnored let extensionWindow = WebExtensionWindow()
    /// The window showing these tabs, so links from other apps can open in the frontmost one.
    @ObservationIgnored weak var window: NSWindow? {
        didSet {
            if let pendingWindowFrame, window != nil {
                restoreWindowFrame(pendingWindowFrame)
            }
            #if LOCAL_DESKTOP_RESTORE
            restorePendingDesktop()
            #endif
        }
    }
    @ObservationIgnored private var pendingWindowFrame: NSRect?

    private(set) var tabs: [BrowserTab] = [] {
        didSet {
            extensions?.tabsDidChange(in: self, from: oldValue)
            onTabsChange?()
        }
    }
    /// Called when tabs open, close, or show another page, so other devices can list them.
    @ObservationIgnored var onTabsChange: (() -> Void)?
    private var closedTabGroups: [[ClosedTab]] = []
    var activeTabID: UUID? {
        didSet {
            guard oldValue != activeTabID else { return }
            if let previousTab = tab(withID: oldValue) {
                // Keep a preview of the page being left for background-tab hover cards.
                previousTab.captureThumbnail(afterScreenUpdates: false)
                previousTab.lastActive = .now
            }
            activeTab?.restore()
            activeTab?.didBecomeSelected()
            extensions?.didActivate(activeTab, previous: tab(withID: oldValue), in: self)
        }
    }
    var addressFocusRequest = 0
    var isShowingClearData = false
    var isShowingImport = false
    /// Shows the bookmark editor under the address bar's star, for ⌘D.
    var isEditingBookmark = false
    @ObservationIgnored private var suspender: TabSuspender?

    private struct ClosedTab {
        let index: Int
        let url: URL?
        let title: String
        /// The tab's back-forward history, restored when it reopens.
        let interactionState: Any?
        let isPinned: Bool
        let isHistory: Bool
    }

    init(downloads: DownloadManager = DownloadManager(), sitePermissions: SitePermissions = SitePermissions(),
         history: HistoryStore? = nil, zoomLevels: ZoomStore = ZoomStore(defaults: nil),
         websiteDataStore: WKWebsiteDataStore = .default(), passwords: PasswordManager? = nil,
         bookmarks: BookmarkStore = BookmarkStore(defaults: nil), contentBlocker: ContentBlocker = ContentBlocker(),
         extensions: WebExtensionStore? = nil, compatibility: SiteCompatibility = SiteCompatibility(),
         profileID: UUID? = nil, openerProfileID: UUID? = nil) {
        self.profileID = websiteDataStore.isPersistent ? profileID : nil
        self.openerProfileID = openerProfileID
        self.downloads = downloads
        self.bookmarks = bookmarks
        self.contentBlocker = contentBlocker
        self.sitePermissions = sitePermissions
        self.history = history
        self.zoomLevels = zoomLevels
        self.compatibility = compatibility
        self.websiteDataStore = websiteDataStore
        self.passwords = websiteDataStore.isPersistent ? passwords : nil
        self.extensions = websiteDataStore.isPersistent ? extensions : nil
        extensionWindow.browser = self
        addTab()
        suspender = TabSuspender(browser: self)
    }

    /// A window of one of the user's profiles.
    convenience init(profile: ProfileData, downloads: DownloadManager) {
        self.init(downloads: downloads, sitePermissions: profile.sitePermissions, history: profile.history,
                  zoomLevels: profile.zoomLevels, websiteDataStore: profile.websiteDataStore,
                  passwords: profile.passwords, bookmarks: profile.bookmarks, contentBlocker: profile.contentBlocker,
                  extensions: profile.extensions, compatibility: profile.compatibility, profileID: profile.id)
    }

    /// A window that keeps nothing once it closes: no history, zoom levels, site permissions, or passwords, and
    /// cookies and site data its tabs share only with each other. It belongs to no profile, but shows the bookmarks
    /// and blocks trackers like the profile that opened it. Downloads and bookmarks still save.
    static func makePrivate(downloads: DownloadManager, openedFrom profile: ProfileData? = nil) -> BrowserModel {
        BrowserModel(downloads: downloads, sitePermissions: SitePermissions(), history: nil,
                     zoomLevels: ZoomStore(defaults: nil), websiteDataStore: .nonPersistent(),
                     bookmarks: profile?.bookmarks ?? BookmarkStore(defaults: nil),
                     contentBlocker: profile?.contentBlocker ?? ContentBlocker(),
                     compatibility: profile?.compatibility ?? SiteCompatibility(), openerProfileID: profile?.id)
    }

    var isPrivate: Bool {
        !websiteDataStore.isPersistent
    }

    /// A configuration for one of the window's pages. Pop-ups get theirs from WebKit, copied from the opener's,
    /// so they keep its data store, and share its content controller, with its tracker blocking and scripts.
    func makeConfiguration() -> WKWebViewConfiguration {
        let configuration = BrowserTab.makeConfiguration()
        configuration.websiteDataStore = websiteDataStore
        contentBlocker.attach(configuration.userContentController)
        PageSaveShortcut.install(in: configuration.userContentController, browser: self)
        if let extensions { configuration.webExtensionController = extensions.controller }
        Passkeys.shared.requestAuthorizationIfNeeded()
        if passwords != nil {
            PasswordAutofill.install(in: configuration.userContentController,
                                     handler: PasswordMessageHandler(browser: self))
        }
        return configuration
    }

    var activeTab: BrowserTab? {
        tab(withID: activeTabID)
    }

    var canReopenClosedTab: Bool {
        !closedTabGroups.isEmpty
    }

    func tab(withID id: UUID?) -> BrowserTab? {
        guard let id else { return nil }
        return tabs.first { $0.id == id }
    }

    private func makeTab(configuration: WKWebViewConfiguration? = nil) -> BrowserTab {
        if configuration == nil, extensions?.isRegistering == true {
            // Let WebKit attach the profile's saved rule lists when creating the page.
            let tab = adopt(BrowserTab(url: nil, title: "", interactionState: nil))
            tab.isNewTab = true
            tab.restore()
            return tab
        }
        return adopt(BrowserTab(configuration: configuration ?? makeConfiguration(), suppliedByWebKit: configuration != nil))
    }

    private func adopt(_ tab: BrowserTab) -> BrowserTab {
        tab.browser = self
        return tab
    }

    func addTab(after tabID: UUID? = nil) {
        let tab = makeTab()
        if let tabID, let index = tabs.firstIndex(where: { $0.id == tabID }) {
            tabs.insert(tab, at: max(index + 1, pinnedCount))
        } else {
            tabs.append(tab)
        }
        activeTabID = tab.id
        requestAddressFocus()
    }

    func showHistory() {
        guard history != nil else { return }
        if let existing = tabs.first(where: { $0.isHistory }) {
            activeTabID = existing.id
            return
        }
        let tab = makeTab()
        tab.isHistory = true
        tabs.append(tab)
        activeTabID = tab.id
    }

    func duplicateTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let original = tabs[index]
        // The copy starts suspended, so selecting it restores the original's history and scroll position.
        let tab = original.url == nil ? makeTab()
            : adopt(BrowserTab(url: original.url, title: original.pageTitle, interactionState: original.interactionState))
        tab.isHistory = original.isHistory
        tab.isPinned = original.isPinned
        tabs.insert(tab, at: index + 1)
        activeTabID = tab.id
    }

    /// An index change alone can't distinguish a move from another tab crossing the selection.
    private(set) var activeTabMoveRevision = 0

    /// Moves a tab to where another one is. A tab moved among the pinned tabs is pinned, and one moved among the
    /// others is unpinned, so the pinned tabs stay first.
    func moveTab(_ id: UUID, to destinationIndex: Int) {
        guard let sourceIndex = tabs.firstIndex(where: { $0.id == id }),
              tabs.indices.contains(destinationIndex),
              sourceIndex != destinationIndex else { return }
        let isPinned = tabs[destinationIndex].isPinned
        tabs.move(fromOffsets: IndexSet(integer: sourceIndex),
                  toOffset: destinationIndex > sourceIndex ? destinationIndex + 1 : destinationIndex)
        tabs[destinationIndex].isPinned = isPinned
        if id == activeTabID { activeTabMoveRevision &+= 1 }
    }

    /// How many tabs at the start of the window are pinned.
    var pinnedCount: Int {
        tabs.prefix(while: \.isPinned).count
    }

    /// Pins a tab after the other pinned tabs, or unpins it to the start of the rest.
    func setPinned(_ isPinned: Bool, for id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), tabs[index].isPinned != isPinned else { return }
        // Publish the reorder once so WebKit sees a move of the existing tab.
        var reordered = tabs
        let tab = reordered.remove(at: index)
        tab.isPinned = isPinned
        reordered.insert(tab, at: reordered.prefix(while: \.isPinned).count)
        tabs = reordered
    }

    /// Whether Close Other Tabs would close anything. Pinned tabs stay open.
    func canCloseOtherTabs(than id: UUID) -> Bool {
        tabs.contains { $0.id != id && !$0.isPinned }
    }

    /// Closes the other tabs, except pinned ones.
    func closeOtherTabs(than id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        let closingIDs = Set(tabs.filter { $0.id != id && !$0.isPinned }.map(\.id))
        rememberClosedTabs(ids: closingIDs)
        tabs.removeAll { closingIDs.contains($0.id) }
        activeTabID = id
    }

    /// Closes the tabs after one, except pinned ones.
    func closeTabs(after id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let closingTabs = tabs[(index + 1)...].filter { !$0.isPinned }
        let closingIDs = Set(closingTabs.map(\.id))
        rememberClosedTabs(ids: closingIDs)
        tabs.removeAll { closingIDs.contains($0.id) }
        if let activeTabID, closingIDs.contains(activeTabID) {
            self.activeTabID = id
        }
    }

    @discardableResult
    func exitActivePageFullscreen() -> Bool {
        guard let webView = activeTab?.webView, webView.fullscreenState != .notInFullscreen else { return false }
        if webView.fullscreenState != .exitingFullscreen {
            Task { @MainActor in
                let exited = try? await webView.callAsyncJavaScript("""
                    if (!document.fullscreenElement) return false;
                    await document.exitFullscreen();
                    return true;
                    """, contentWorld: .defaultClient) as? Bool
                if exited != true, webView.fullscreenState != .notInFullscreen,
                   webView.fullscreenState != .exitingFullscreen {
                    webView.closeAllMediaPresentations(completionHandler: nil)
                }
            }
        }
        return true
    }

    func closeActiveTab() {
        guard !exitActivePageFullscreen(), let activeTabID else { return }
        closeTab(activeTabID)
    }

    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        if tabs.count == 1, let window {
            window.performClose(nil)
            return
        }
        rememberClosedTabs(ids: [id])
        tabs.remove(at: index)
        if activeTabID == id {
            activeTabID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
        }
    }

    /// Records one close action, including each tab's original position and history.
    private func rememberClosedTabs(ids: Set<UUID>) {
        let group = tabs.enumerated().compactMap { index, tab -> ClosedTab? in
            guard ids.contains(tab.id) else { return nil }
            let isBlank = tab.isNewTab || tab.url == nil
            let closed = ClosedTab(index: index, url: isBlank ? nil : tab.url, title: tab.pageTitle,
                                   interactionState: isBlank ? nil : tab.interactionState, isPinned: tab.isPinned, isHistory: tab.isHistory)
            tab.releasePage()
            return closed
        }
        guard !group.isEmpty else { return }
        closedTabGroups.append(group)
        if closedTabGroups.count > 10 { closedTabGroups.removeFirst() }
    }

    func reopenClosedTab() {
        guard let group = closedTabGroups.popLast() else { return }
        var restored = tabs
        var lastReopened: BrowserTab?
        for closed in group {
            let tab = closed.url == nil ? makeTab()
                : adopt(BrowserTab(url: closed.url, title: closed.title, interactionState: closed.interactionState))
            tab.isHistory = closed.isHistory
            tab.isPinned = closed.isPinned
            let pinnedCount = restored.prefix(while: \.isPinned).count
            let index = closed.isPinned ? min(closed.index, pinnedCount)
                : min(restored.count, max(pinnedCount, closed.index))
            restored.insert(tab, at: index)
            lastReopened = tab
        }
        tabs = restored
        if group.count == 1 || activeTabID == nil {
            activeTabID = lastReopened?.id
            if lastReopened?.isNewTab == true, lastReopened?.isHistory == false { requestAddressFocus() }
        }
    }

    /// Opens a tab after the opener and any tabs it opened before, like a page's pop-up or a ⌘-clicked link. A pinned
    /// opener's tabs open first after the pinned tabs. Pass WebKit's configuration for a pop-up, or a request to load.
    @discardableResult
    func openChildTab(of opener: BrowserTab, configuration: WKWebViewConfiguration? = nil,
                      loading request: URLRequest? = nil, select: Bool) -> BrowserTab {
        let tab = makeTab(configuration: configuration)
        tab.isNewTab = false
        tab.openerID = opener.id
        tab.isPopUp = configuration != nil
        // Background tabs lay out at the size they'll be shown at.
        tab.contentView.frame = opener.contentView.frame
        var index = max((tabs.firstIndex { $0.id == opener.id } ?? tabs.count - 1) + 1, pinnedCount)
        while tabs.indices.contains(index), tabs[index].openerID == opener.id {
            index += 1
        }
        tabs.insert(tab, at: index)
        if let request { tab.loadRequest(request) }
        if select { activeTabID = tab.id }
        return tab
    }

    func selectTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        activeTabID = tabs[index].id
    }

    func selectLastTab() {
        guard !tabs.isEmpty else { return }
        selectTab(at: tabs.count - 1)
    }

    func switchTab(by offset: Int) {
        guard let currentIndex = tabs.firstIndex(where: { $0.id == activeTabID }),
              !tabs.isEmpty else { return }
        selectTab(at: (currentIndex + offset + tabs.count) % tabs.count)
    }

    func open(_ url: URL, inNewTab: Bool = false) {
        let extensionConfiguration = extensions?.pageConfiguration(for: url)
        if inNewTab || activeTab == nil || extensionConfiguration != nil {
            let tab = makeTab(configuration: extensionConfiguration)
            tabs.append(tab)
            activeTabID = tab.id
        }
        activeTab?.load(url)
    }

    /// Opens links from other apps in new tabs, using the window's only tab if it's a new tab.
    func openInNewTabs(_ urls: [URL]) {
        for url in urls {
            open(url, inNewTab: !isBlank)
        }
    }

    func navigate(to input: String) {
        guard let url = BrowserAddress.url(for: input) else { return }
        activeTab?.load(url)
    }

    func reload() {
        guard let activeTabID else { return }
        reloadTab(activeTabID)
    }

    func reloadTab(_ id: UUID) {
        guard let tab = tab(withID: id), !tab.isNewTab else { return }
        tab.reload()
    }

    func stopLoading() {
        activeTab?.stopLoading()
    }

    func goBack() {
        activeTab?.goBack()
    }

    func goForward() {
        activeTab?.goForward()
    }

    func go(to item: WKBackForwardListItem) {
        activeTab?.webView?.go(to: item)
    }

    func requestAddressFocus() {
        addressFocusRequest += 1
    }

    /// Whether the window only has a new tab, so a restored session can take its place.
    var isBlank: Bool {
        tabs.count == 1 && tabs[0].isNewTab && !tabs[0].isHistory
    }

    #if LOCAL_DESKTOP_RESTORE
    @ObservationIgnored private var pendingDesktop: UUID?

    private func restorePendingDesktop() {
        guard let pendingDesktop, let window else { return }
        // SwiftUI finishes ordering newly created windows on the active Space first.
        Task { @MainActor [weak self, weak window] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, let window, self.window === window, self.pendingDesktop == pendingDesktop else { return }
            self.pendingDesktop = nil
            DesktopSpaces.shared?.restore(pendingDesktop, for: window)
        }
    }

    private var desktopUUID: UUID? {
        guard !isPrivate else { return nil }
        return pendingDesktop ?? window.flatMap { DesktopSpaces.shared?.desktop(of: $0) }
    }
    #else
    private var desktopUUID: UUID? { nil }
    #endif

    func windowSession() -> WindowSession {
        WindowSession(tabs: tabs.map { tab in
            let isBlank = tab.isNewTab || tab.url == nil
            return TabSession(url: isBlank ? nil : tab.url, title: tab.pageTitle,
                              interactionState: isBlank ? nil : tab.interactionState as? Data, isPinned: tab.isPinned, isHistory: tab.isHistory ? true : nil)
        }, selectedIndex: tabs.firstIndex { $0.id == activeTabID } ?? 0, profileID: profileID,
        frame: window.flatMap { $0.styleMask.contains(.fullScreen) ? nil : $0.frame } ?? pendingWindowFrame,
        desktopUUID: desktopUUID)
    }

    func restoreWindowFrame(_ frame: NSRect) {
        guard frame.minX.isFinite, frame.minY.isFinite,
              frame.width.isFinite, frame.height.isFinite, frame.width > 0, frame.height > 0 else { return }
        guard let window else {
            pendingWindowFrame = frame
            return
        }
        pendingWindowFrame = nil
        let midpoint = NSPoint(x: frame.midX, y: frame.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(midpoint) })
                ?? window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let width = min(visible.width, max(window.minSize.width, frame.width))
        let height = min(visible.height, max(window.minSize.height, frame.height))
        window.setFrame(NSRect(x: min(visible.maxX - width, max(visible.minX, frame.minX)),
                               y: min(visible.maxY - height, max(visible.minY, frame.minY)),
                               width: width, height: height), display: true)
    }

    /// Replaces the window's tabs with a saved window's. They start suspended, so only the selected tab loads.
    /// Pinned tabs come first, even from a file that saved them elsewhere.
    func restoreSession(_ session: WindowSession) {
        if let frame = session.frame { restoreWindowFrame(frame) }
        #if LOCAL_DESKTOP_RESTORE
        if !isPrivate {
            pendingDesktop = session.desktopUUID
            restorePendingDesktop()
        }
        #endif
        guard !session.tabs.isEmpty else { return }
        tabs.forEach { $0.stopWaitingForSelection() }
        let restored = session.tabs.map { saved in
            let tab = saved.url == nil ? makeTab()
                : adopt(BrowserTab(url: saved.url, title: saved.title, interactionState: saved.interactionState))
            tab.isHistory = saved.isHistory == true && saved.url == nil && history != nil
            tab.isPinned = saved.isPinned
            return tab
        }
        let selectedID = restored[min(max(session.selectedIndex, 0), restored.count - 1)].id
        tabs = restored.filter(\.isPinned) + restored.filter { !$0.isPinned }
        activeTabID = selectedID
    }

    // MARK: Find

    func showFindBar() { activeTab?.performFind(.showFindInterface) }

    func findNext(backwards: Bool = false) {
        activeTab?.performFind(backwards ? .previousMatch : .nextMatch)
    }

    func useSelectionForFind() { activeTab?.performFind(.setSearchString) }

    // MARK: Zoom

    var canZoom: Bool {
        activeTab.map { !$0.isNewTab && !$0.isSuspended } ?? false
    }

    func zoomIn() {
        guard canZoom, let tab = activeTab else { return }
        tab.setZoom(ZoomStore.level(after: tab.pageZoom))
    }

    func zoomOut() {
        guard canZoom, let tab = activeTab else { return }
        tab.setZoom(ZoomStore.level(before: tab.pageZoom))
    }

    func resetZoom() {
        guard canZoom else { return }
        activeTab?.setZoom(1)
    }

    // MARK: Print

    /// Prints the active page, with the print panel as a sheet on its window.
    func printActivePage() {
        guard let tab = activeTab, !tab.isNewTab, let webView = tab.webView, let window = webView.window else { return }
        let printInfo = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        printInfo.isHorizontallyCentered = false
        printInfo.isVerticallyCentered = false
        let operation = webView.printOperation(with: printInfo)
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        // WebKit prints blank pages unless the operation's view has a size.
        operation.view?.frame = webView.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    // MARK: Manual fullscreen diagnostics

    func recordFullscreenDisplayIssue(to file: URL = URL.libraryDirectory.appending(path: "Logs/Browser/fullscreen.log")) {
        guard let tab = activeTab, let webView = tab.webView else { return }
        let report = UUID().uuidString
        let parent = webView.superview
        let layer = webView.layer
        let nativeState = [
            "state=\(webView.fullscreenState.rawValue)",
            "frame=\(NSStringFromRect(webView.frame))",
            "bounds=\(NSStringFromRect(webView.bounds))",
            "parent=\(parent.map { String(describing: type(of: $0)) } ?? "nil")",
            "parentBounds=\(parent.map { NSStringFromRect($0.bounds) } ?? "nil")",
            "window=\(webView.window?.windowNumber ?? -1)",
            "browserWindow=\(window?.windowNumber ?? -1)",
            "visible=\(webView.window?.isVisible ?? false)",
            "unoccluded=\(webView.window?.occlusionState.contains(.visible) ?? false)",
            "visibleRect=\(NSStringFromRect(webView.visibleRect))",
            "viewportRepairs=\(tab.fullscreenViewportRepairs)",
            "hidden=\(webView.isHiddenOrHasHiddenAncestor)",
            "hasLayer=\(layer != nil)",
            "layerHidden=\(layer?.isHidden ?? false)",
            "layerOpacity=\(layer?.opacity ?? 0)",
            "loading=\(webView.isLoading)",
        ].joined(separator: " ")
        let phase = switch webView.fullscreenState {
        case .notInFullscreen: "Inline"
        case .enteringFullscreen: "Entering Fullscreen"
        case .inFullscreen: "Fullscreen"
        case .exitingFullscreen: "Exiting Fullscreen"
        @unknown default: "Unknown"
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS zzz xxx"
        let timestamp = formatter.string(from: .now)
        let prefix = "[\(timestamp)] [\(phase)] \(Bundle.main.bundleURL.lastPathComponent) pid=\(getpid()) \(report)"
        // Keep the native snapshot even if the web process stops responding.
        Self.appendDisplayReport("\(prefix) \(nativeState)\n", to: file)
        guard webView.fullscreenState == .inFullscreen else { return }
        Task { [weak webView] in
            guard let webView, webView.fullscreenState == .inFullscreen else { return }
            let sample = try? await webView.callAsyncJavaScript(Self.videoSample, contentWorld: .defaultClient) as? String
            Self.appendDisplayReport("\(prefix) video=\(sample ?? "unavailable")\n", to: file)
        }
    }

    // Sample only on request. Keep page text, addresses and media URLs out of the log.
    private static let videoSample = """
        const root = document.fullscreenElement;
        const videos = root instanceof HTMLVideoElement ? [root] : [...(root ?? document).querySelectorAll('video')];
        const video = videos.find(v => !v.paused && !v.ended) ?? videos[0];
        const result = {fullscreen: root?.tagName, visibility: document.visibilityState,
                        viewport: [innerWidth, innerHeight], videos: videos.length};
        if (!video) return JSON.stringify(result);
        const start = performance.now();
        const time = video.currentTime;
        const quality = video.getVideoPlaybackQuality();
        let resizes = 0, presented = false, intersection = null, intersectionChanges = 0;
        const observer = new IntersectionObserver(entries => {
            for (const entry of entries) {
                if (intersection !== null) ++intersectionChanges;
                intersection = entry.intersectionRatio;
            }
        }, {threshold: [0, 0.5, 1]});
        observer.observe(video);
        const onResize = () => ++resizes;
        const callback = video.requestVideoFrameCallback(() => { presented = true; });
        window.addEventListener('resize', onResize);
        await new Promise(resolve => setTimeout(resolve, 500));
        observer.disconnect();
        window.removeEventListener('resize', onResize);
        video.cancelVideoFrameCallback(callback);
        const end = video.getVideoPlaybackQuality();
        const {x, y, width, height} = video.getBoundingClientRect();
        const style = getComputedStyle(video);
        return JSON.stringify({...result, elapsedMs: Math.round(performance.now() - start),
            advancedMs: Math.round((video.currentTime - time) * 1000), paused: video.paused,
            readyState: video.readyState, error: video.error?.code, presented,
            frames: end.totalVideoFrames - quality.totalVideoFrames,
            dropped: end.droppedVideoFrames - quality.droppedVideoFrames, resizes, intersection, intersectionChanges,
            sourceSize: [video.videoWidth, video.videoHeight], rect: [x, y, width, height],
            display: style.display, opacity: style.opacity, visibilityCSS: style.visibility,
            stillFullscreen: !!root && document.fullscreenElement === root});
        """

    private static func appendDisplayReport(_ line: String, to file: URL) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            Logger(subsystem: "dev.athas.browser", category: "fullscreen-display")
                .error("Failed to create diagnostic directory: \(error.localizedDescription, privacy: .public)")
            return
        }
        let fd = Darwin.open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        defer { if fd >= 0 { Darwin.close(fd) } }
        let data = Data(line.utf8)
        if fd < 0 || data.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) != data.count {
            Logger(subsystem: "dev.athas.browser", category: "fullscreen-display")
                .error("Failed to append diagnostic: \(line, privacy: .public)")
        }
    }

    func showWebInspector() {
        guard let tab = activeTab, !tab.isNewTab, let webView = tab.webView else { return }
        WebInspector.show(for: webView)
    }

    /// Background tabs that can be suspended to free memory, least recently used first. A pop-up and its opener
    /// can script each other, so neither is suspended while both are open.
    var suspendableTabs: [BrowserTab] {
        var linkedIDs = Set<UUID>()
        for tab in tabs where tab.isPopUp {
            guard let openerID = tab.openerID, self.tab(withID: openerID) != nil else { continue }
            linkedIDs.formUnion([tab.id, openerID])
        }
        return tabs
            .filter { $0.id != activeTabID && $0.canSuspend && !linkedIDs.contains($0.id) }
            .sorted { $0.lastActive < $1.lastActive }
    }

    /// Suspends the tabs in order, except pages playing media. Each is checked again after asking WebKit about
    /// media, since it might have been selected in the meantime.
    func suspendTabs(_ candidates: [BrowserTab]) async {
        for tab in candidates {
            guard !(await tab.isPlayingMedia()), suspendableTabs.contains(where: { $0 === tab }) else { continue }
            tab.suspend()
        }
    }
}

#if LOCAL_DESKTOP_RESTORE
/// Opt in on the local Browser target only. Resolve private symbols at runtime so
/// a missing API or a deleted desktop never prevents normal session restoration.
@MainActor
private final class DesktopSpaces {
    static let shared = DesktopSpaces()

    private typealias Connection = @convention(c) () -> Int32
    private typealias Displays = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias Membership = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias Move = @convention(c) (Int32, CFArray, UInt64) -> Void

    private let connection: Int32
    private let displays: Displays
    private let membership: Membership
    private let move: Move

    private init?() {
        guard let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else {
            return nil
        }
        guard let main = dlsym(library, "SLSMainConnectionID"),
              let screens = dlsym(library, "SLSCopyManagedDisplaySpaces"),
              let spaces = dlsym(library, "SLSCopySpacesForWindows"),
              let relocate = dlsym(library, "SLSMoveWindowsToManagedSpace") else {
            dlclose(library)
            return nil
        }
        connection = unsafeBitCast(main, to: Connection.self)()
        displays = unsafeBitCast(screens, to: Displays.self)
        membership = unsafeBitCast(spaces, to: Membership.self)
        move = unsafeBitCast(relocate, to: Move.self)
    }

    /// Space numbers can change across logins. Only persist ordinary desktop UUIDs.
    private func desktops() -> [UUID: UInt64] {
        guard let screens = displays(connection)?.takeRetainedValue() as? [[String: Any]] else { return [:] }
        var result: [UUID: UInt64] = [:]
        for screen in screens {
            guard let spaces = screen["Spaces"] as? [[String: Any]] else { continue }
            for space in spaces where space["type"] as? Int == 0 {
                guard let name = space["uuid"] as? String, let uuid = UUID(uuidString: name),
                      let number = space["ManagedSpaceID"] as? UInt64 else { continue }
                result[uuid] = number
            }
        }
        return result
    }

    private func currentSpace(of window: NSWindow) -> UInt64? {
        guard window.windowNumber > 0, !window.styleMask.contains(.fullScreen),
              !window.collectionBehavior.contains(.canJoinAllSpaces),
              let ids = membership(connection, 7, [window.windowNumber] as CFArray)?.takeRetainedValue() as? [UInt64],
              ids.count == 1 else { return nil }
        return ids.first
    }

    func desktop(of window: NSWindow) -> UUID? {
        guard let number = currentSpace(of: window) else { return nil }
        return desktops().first { $0.value == number }?.key
    }

    func restore(_ uuid: UUID, for window: NSWindow) {
        guard let current = currentSpace(of: window) else { return }
        let available = desktops()
        guard let target = available[uuid], target != current, available.values.contains(current) else { return }
        move(connection, [window.windowNumber] as CFArray, target)
    }
}
#endif

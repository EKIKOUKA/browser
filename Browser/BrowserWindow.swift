import SwiftUI
import WebKit

private struct AddressBarFrameKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

struct CompactNavigationFrames: PreferenceKey {
    enum Part { case leading, tabs, trailing }
    static let defaultValue: [Part: Anchor<CGRect>] = [:]

    static func reduce(value: inout [Part: Anchor<CGRect>], nextValue: () -> [Part: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct FullScreenTabPreview: NSViewRepresentable {
    let tabFrame: CGRect
    let browserFrame: CGRect
    let width: CGFloat
    let card: AnyView

    func makeNSView(context: Context) -> AnchorView { AnchorView() }

    func updateNSView(_ view: AnchorView, context: Context) {
        view.update(from: self)
    }

    static func dismantleNSView(_ view: AnchorView, coordinator: ()) {
        view.hidePreview()
    }

    final class AnchorView: NSView {
        private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: true)
        private let host = NSHostingView(rootView: AnyView(EmptyView()))
        private var preview: FullScreenTabPreview?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = true
            host.sizingOptions = []
            panel.contentView = host
        }

        required init?(coder: NSCoder) { nil }

        func update(from preview: FullScreenTabPreview) {
            self.preview = preview
            host.rootView = AnyView(preview.card.frame(maxWidth: .infinity, maxHeight: .infinity,
                                                      alignment: .topLeading))
            positionPreview()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            positionPreview()
        }

        override func layout() {
            super.layout()
            positionPreview()
        }

        private func positionPreview() {
            guard let window, let preview, !bounds.isEmpty else {
                hidePreview()
                return
            }
            let tab = window.convertToScreen(convert(preview.tabFrame, to: nil))
            let edge = BrowserChrome.edgeInset
            let left = min(max(tab.minX, preview.browserFrame.minX + edge),
                           preview.browserFrame.maxX - preview.width - edge)
            let top = min(tab.minY - 6, preview.browserFrame.maxY)
            let frame = CGRect(x: left, y: preview.browserFrame.minY, width: preview.width,
                               height: max(1, top - preview.browserFrame.minY))
            if panel.frame != frame { panel.setFrame(frame, display: true) }
            // Parenting to the reveal window keeps the card above its chrome
            // and moves it along with the toolbar during AppKit's animation.
            if panel.parent !== window {
                panel.parent?.removeChildWindow(panel)
                window.addChildWindow(panel, ordered: .above)
            }
        }

        func hidePreview() {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }
}

struct BrowserWindow: View {
    let profiles: ProfileStore
    let session: SessionStore?
    /// Pages the window opens once it appears, such as a bookmark opened in a new window.
    private let initialURLs: [URL]
    @State private var browser: BrowserModel
    @State private var address = ""
    /// What the user typed, without the inline completion.
    @State private var typedAddress = ""
    @State private var completionStart: Int?
    @State private var suggestions: [AddressSuggestion] = []
    @State private var selectedSuggestion: Int?
    @State private var addressBlurRequest = 0
    @State private var hoverCardTabID: UUID?
    @State private var isFullScreen = false
    @State private var showsFullScreenAddress = false
    @State private var addressIsFocused = false
    @State private var compactRestoreFrame: NSRect?
    @State private var compactAddressTabID: UUID?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @AppStorage(BookmarksBarVisibility.storageKey) private var bookmarksBarVisibility = BookmarksBarVisibility.always
    @AppStorage(TabLayout.storageKey) private var tabLayout = TabLayout.compact

    private var showsTopChrome: Bool { !isFullScreen || (showsFullScreenAddress && !showsCompactTabs) }

    private var pinsCompactToolbar: Bool { isFullScreen && isEditingCompactAddress }

    private var showsCompactTabs: Bool { tabLayout == .compact }

    private var isEditingCompactAddress: Bool {
        showsCompactTabs && compactAddressTabID != nil && compactAddressTabID == browser.activeTabID
    }

    private var bookmarks: BookmarkStore {
        browser.bookmarks
    }

    private var contentBlocker: ContentBlocker {
        browser.contentBlocker
    }

    /// The active page, when it's a web page another device's browser can open.
    private var handoffURL: URL? {
        guard let tab = browser.activeTab, !tab.isNewTab, tab.loadError == nil, let url = tab.url,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    /// The window's profile, or the one that opened a private window.
    private var profile: BrowserProfile {
        profiles.profile(for: browser) ?? profiles.defaultProfile
    }

    /// The profile's history and website data, which History ▸ Clear History and Website Data clears.
    private var browsingData: BrowsingData {
        profiles.data(for: profile.id).browsingData
    }

    private var accent: Color {
        browser.isPrivate ? Color(red: 0.58, green: 0.50, blue: 0.86) : profile.color.color
    }

    /// Opens in the requested profile, or else the profile of the saved window it's about to restore, or the default
    /// profile. A private window keeps its cookies and site data apart from other windows, and only until it closes;
    /// its request names the profile that opened it.
    init(profiles: ProfileStore, downloads: DownloadManager, session: SessionStore?,
         request: ProfileWindowRequest? = nil, isPrivate: Bool = false) {
        self.profiles = profiles
        self.session = isPrivate ? nil : session
        initialURLs = request?.urls ?? []
        let profileID = request?.profileID ?? (isPrivate ? nil : session?.nextPendingProfileID)
        let profile = profiles.data(for: profileID)
        _browser = State(initialValue: isPrivate ? .makePrivate(downloads: downloads, openedFrom: profile)
                                                 : BrowserModel(profile: profile, downloads: downloads))
    }

    var body: some View {
        // The main column keeps one identity across layouts, so switching layouts doesn't rebuild the page host.
        HStack(spacing: 0) {
            if tabLayout == .vertical {
                TabStrip(browser: browser, layout: .vertical, isFullScreen: isFullScreen,
                         hoverCardTabID: $hoverCardTabID)
                    .privateChrome(browser.isPrivate)
                    .frame(width: BrowserChrome.sidebarWidth)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            VStack(spacing: 0) {
                if showsTopChrome && tabLayout == .horizontal {
                    TabStrip(browser: browser, layout: .horizontal, isFullScreen: isFullScreen,
                             hoverCardTabID: $hoverCardTabID)
                        .privateChrome(browser.isPrivate)
                        .transition(.opacity)
                }
                mainColumn
            }
        }
        .toolbar {
            if isFullScreen && showsCompactTabs {
                ToolbarItem(placement: .principal) {
                    navigationRow(leading: 0)
                        .frame(minWidth: 120, idealWidth: fullScreenToolbarWidth, maxWidth: fullScreenToolbarWidth)
                        .overlayPreferenceValue(TabFrameKey.self, fullScreenHoverAnchor)
                        .tint(accent)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        // Keep a single tab strip mounted while the system moves the toolbar
        // between the reveal window and the main window.
        .windowToolbarFullScreenVisibility(pinsCompactToolbar ? .visible : .onHover)
        .overlayPreferenceValue(TabFrameKey.self) { tabFrames in
            hoverCard(tabFrames: tabFrames)
                .privateChrome(browser.isPrivate)
        }
        .overlayPreferenceValue(AddressBarFrameKey.self) { anchor in
            suggestionList(below: anchor)
                .privateChrome(browser.isPrivate)
        }
        .animation(.snappy(duration: 0.25), value: tabLayout)
        .onChange(of: tabLayout) { _, _ in
            hoverCardTabID = nil
            if isFullScreen { finishEditingAddress() }
        }
        .onChange(of: showsCompactTabs) { _, _ in compactAddressTabID = nil }
        .onChange(of: isFullScreen) { _, _ in
            showsFullScreenAddress = false
            finishEditingAddress()
            hoverCardTabID = nil
        }
        .onChange(of: browser.addressFocusRequest) { _, _ in
            if isFullScreen && !showsCompactTabs { showsFullScreenAddress = true }
            if showsCompactTabs { compactAddressTabID = browser.activeTabID }
        }
        .background {
            WindowGlassBackground(isDark: browser.isPrivate)
            if browser.isPrivate {
                BrowserChrome.privateTint.ignoresSafeArea()
            } else if profiles.profiles.count > 1 {
                // Tells profiles' windows apart at a glance.
                profile.color.color.opacity(0.12).ignoresSafeArea()
            }
        }
        .background(
            WindowChromeConfigurator(
                titlebarHeight: windowChromeHeight,
                isFullScreen: $isFullScreen,
                fullScreenAccessory: fullScreenAccessory,
                fullScreenAccessoryHeight: fullScreenAccessoryHeight,
                onWindowChange: { [browser] window in
                    if let window {
                         browser.window = window
                    }
                },
                handleKeyDown: { [weak browser] event in
                    guard let browser else { return false }
                    return Self.handleBrowserShortcut(event, browser: browser)
                },
                handleNativeClose: { [weak browser] in
                    guard let browser, let event = NSApp.currentEvent else { return false }
                    return BrowserCloseCommand.shared.interceptNativeClose(event, browser: browser)
                }
            ) {
                session?.detach(browser)
                browser.extensions?.didCloseWindow(browser)
                browser.tabs.forEach { $0.releasePage() }
                browser.onTabsChange?()
                browser.window = nil
            }
        )
        .ignoresSafeArea(.container, edges: .top)
        .tint(accent)
        .focusedSceneValue(\.browserModel, browser)
        // Hands the page off to a nearby iPhone, iPad, or Mac. Private windows don't.
        .userActivity(NSUserActivityTypeBrowsingWeb, element: browser.isPrivate ? nil : handoffURL) { url, activity in
            activity.webpageURL = url
            activity.title = browser.activeTab?.pageTitle
            activity.isEligibleForHandoff = true
        }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            if let url = activity.webpageURL, ExternalURLRouter.canOpen(url) { browser.open(url, inNewTab: !browser.isBlank) }
        }
        .onChange(of: browser.activeTabID) { _, activeTabID in
            if compactAddressTabID != nil && compactAddressTabID != activeTabID {
                compactAddressTabID = nil
                addressIsFocused = false
            }
            address = browser.activeTab?.url?.absoluteString ?? ""
            completionStart = nil
            closeSuggestions()
            browser.isEditingBookmark = false
        }
        .onChange(of: addressIsFocused) { _, isFocused in
            guard !isFocused else { return }
            let focusRequest = browser.addressFocusRequest
            // A click on a suggestion takes focus first, so the list stays a moment for the click to land.
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                guard !addressIsFocused, browser.addressFocusRequest == focusRequest else { return }
                closeSuggestions()
                compactAddressTabID = nil
                showsFullScreenAddress = false
            }
        }
        .sheet(isPresented: $browser.isShowingClearData) {
            ClearDataView(data: browsingData)
        }
        .sheet(isPresented: $browser.isShowingImport) {
            BrowserImportView(profiles: profiles, profileID: profile.id)
        }
        .onAppear {
            profiles.register(browser)
            browser.extensions?.didOpenWindow(browser)
            if let session {
                for profileID in session.attach(browser) {
                    openWindow(id: BrowserApp.windowID,
                               value: ProfileWindowRequest(profileID: profileID ?? profiles.defaultProfileID))
                }
            }
            ExternalURLRouter.shared.register(browser, openWindow: openWindow)
            if !initialURLs.isEmpty {
                browser.openInNewTabs(initialURLs)
            }
            if !showsCompactTabs && browser.activeTab?.isNewTab == true && browser.activeTab?.isHistory == false {
                browser.requestAddressFocus()
            }
        }
    }

    @ViewBuilder
    private func suggestionList(below anchor: Anchor<CGRect>?) -> some View {
        if !suggestions.isEmpty, anchor != nil || pinsCompactToolbar {
            GeometryReader { geometry in
                let frame = anchor.map { geometry[$0] } ?? toolbarEditorFrame(in: geometry.size)
                let width = min(max(frame.width, 440), max(0, geometry.size.width - 16))
                let x = max(8, min(frame.midX - width / 2, geometry.size.width - width - 8))
                let y = frame.maxY + 6
                AddressSuggestionList(suggestions: suggestions, selectedIndex: selectedSuggestion,
                                      availableHeight: max(0, geometry.size.height - y - 8),
                                      preview: previewSuggestion, choose: open)
                    .frame(width: width)
                    .offset(x: x, y: y)
                    .task(id: typedAddress) { await fetchSuggestions(for: typedAddress) }
            }
            .transition(.opacity)
        }
    }

    // Toolbar preferences don't cross the AppKit hosting boundary. Use the
    // field editor's screen position to anchor suggestions in the content overlay.
    private func toolbarEditorFrame(in size: CGSize) -> CGRect {
        let fallback = CGRect(x: size.width / 2 - 220, y: 0, width: 440, height: windowChromeHeight)
        guard let window = browser.window, let content = window.contentView,
              let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSTextField, let host = field.window else { return fallback }
        let screenFrame = host.convertToScreen(field.convert(field.bounds, to: nil))
        let bounds = window.convertToScreen(content.convert(content.bounds, to: nil))
        return CGRect(x: screenFrame.minX - bounds.minX, y: 0, width: screenFrame.width,
                      height: max(windowChromeHeight, bounds.maxY - screenFrame.minY))
    }

    // MARK: Address bar

    private func editAddress(_ text: String) {
        // Typing more of the text completes it again; deleting doesn't, so the deleted completion stays gone.
        let isAppending = text.count > typedAddress.count && text.hasPrefix(typedAddress)
        typedAddress = text
        selectedSuggestion = nil
        suggestions = AddressSuggestions.results(text, pages: browser.history?.pages ?? [],
                                                 bookmarks: bookmarks.bookmarks, browser: browser, engine: .current)
        if isAppending, let completion = AddressSuggestions.inlineCompletion(of: text, with: suggestions.first) {
            completionStart = (text as NSString).length
            address = completion
        } else {
            completionStart = nil
        }
    }

    private func fetchSuggestions(for text: String) async {
        let engine = SearchEngine.current
        guard !browser.isPrivate, let url = engine.suggestionURL(for: text) else { return }

        do {
            try await Task.sleep(for: .milliseconds(220))
            let extra = try await engine.suggestions(from: url, excluding: text)
            guard !Task.isCancelled, typedAddress == text,
                  let index = suggestions.firstIndex(where: { $0.kind == .search(engine) }) else { return }
            suggestions.insert(contentsOf: extra, at: index + 1)
            if let selectedSuggestion, selectedSuggestion > index {
                self.selectedSuggestion = selectedSuggestion + extra.count
            }
        } catch {
            // Local results remain usable offline and during rapid edits.
        }
    }

    private func previewSuggestion(_ index: Int?) {
        guard !suggestions.isEmpty else { return }
        selectedSuggestion = index
        guard let index, suggestions.indices.contains(index) else {
            address = typedAddress
            completionStart = nil
            return
        }
        let value = suggestions[index].preview
        completionStart = value.lowercased().hasPrefix(typedAddress.lowercased()) ? typedAddress.utf16.count : 0
        address = value
    }

    private func performAddressCommand(_ command: AddressField.Command) -> Bool {
        switch command {
        case .moveDown, .moveUp:
            guard !suggestions.isEmpty else { return false }
            let offset = command == .moveDown ? 1 : -1
            let index = (selectedSuggestion ?? -1) + offset
            previewSuggestion(index < 0 ? nil : min(index, suggestions.count - 1))
            return true
        case .submit:
            if let selectedSuggestion, suggestions.indices.contains(selectedSuggestion) {
                open(suggestions[selectedSuggestion])
            } else {
                browser.navigate(to: address)
                finishEditingAddress()
            }
            return true
        case .cancel:
            if suggestions.isEmpty {
                address = browser.activeTab?.url?.absoluteString ?? ""
                typedAddress = address
                if isEditingCompactAddress || showsFullScreenAddress { finishEditingAddress() }
            } else {
                address = typedAddress
                closeSuggestions()
            }
            completionStart = nil
            return true
        }
    }

    private func open(_ suggestion: AddressSuggestion) {
        // The list can report a click more than once before it closes.
        guard !suggestions.isEmpty else { return }
        address = suggestion.url.absoluteString
        finishEditingAddress()
        if case .tab(let id) = suggestion.kind, browser.tabs.contains(where: { $0.id == id }) {
            browser.activeTabID = id
        } else {
            browser.open(suggestion.url)
        }
    }

    private func finishEditingAddress() {
        closeSuggestions()
        completionStart = nil
        addressBlurRequest += 1
        showsFullScreenAddress = false
        if isEditingCompactAddress {
            compactAddressTabID = nil
            addressIsFocused = false
        }
    }

    private func closeSuggestions() {
        suggestions = []
        selectedSuggestion = nil
        typedAddress = ""
    }

    private var showsBookmarksBar: Bool {
        !bookmarks.root.isEmpty && bookmarksBarVisibility.isVisible(onNewTab: browser.activeTab?.isNewTab ?? true)
    }

    private var fullScreenAccessory: AnyView? {
        // Non-compact layouts still edit the address in the content area.
        guard isFullScreen, !showsFullScreenAddress else { return nil }
        if showsCompactTabs {
            return fullScreenBookmarks
        }
        return AnyView(
            VStack(spacing: 0) {
                if tabLayout == .horizontal {
                    TabStrip(browser: browser, layout: .horizontal, isFullScreen: true,
                             hoverCardTabID: $hoverCardTabID)
                        .privateChrome(browser.isPrivate)
                }
                topNavigation(leadingInset: BrowserChrome.edgeInset,
                              navigationLeading: BrowserChrome.edgeInset)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .overlayPreferenceValue(TabFrameKey.self, fullScreenHoverAnchor)
            .tint(accent)
        )
    }

    private var fullScreenBookmarks: AnyView? {
        guard isFullScreen, !showsFullScreenAddress, showsCompactTabs, showsBookmarksBar else { return nil }
        return AnyView(BookmarksBar(bookmarks: bookmarks, browser: browser)
            .padding(.bottom, 4)
            .background(.regularMaterial)
            .privateChrome(browser.isPrivate)
            .tint(accent))
    }

    private var fullScreenToolbarWidth: CGFloat {
        let windowWidth = browser.window?.frame.width ?? 640
        return max(120, windowWidth - BrowserChrome.windowButtonsTrailing(titlebarHeight: windowChromeHeight) - 24)
    }

    private var fullScreenAccessoryHeight: CGFloat {
        if showsCompactTabs { return BookmarksBar.height + 4 }
        let horizontalTabs = tabLayout == .horizontal ? BrowserChrome.tabRowHeight : 0
        return horizontalTabs + BrowserChrome.navigationBarHeight
            + (showsBookmarksBar ? BookmarksBar.height + 4 : 0)
    }

    /// Navigation, bookmarks, and the page. In the vertical layout the sidebar supplies the leading inset.
    private var mainColumn: some View {
        let leadingInset = tabLayout == .vertical ? 0 : BrowserChrome.edgeInset
        let compactPage = tabLayout == .compact
        let pageShape = RoundedRectangle(cornerRadius: compactPage ? 0 : 12, style: .continuous)
        let navigationLeading = tabLayout == .compact && !isFullScreen
            ? BrowserChrome.windowButtonsTrailing(titlebarHeight: windowChromeHeight) + 8
            : leadingInset

        return VStack(spacing: 0) {
            if showsTopChrome {
                topNavigation(leadingInset: leadingInset, navigationLeading: navigationLeading)
            }

            if let tab = browser.activeTab {
                Group {
                    if tab.isHistory, let history = browser.history {
                        HistoryView(history: history) { url, inNewTab in
                            browser.open(url, inNewTab: inNewTab)
                        }
                    } else if tab.isNewTab {
                        NewTabView(bookmarks: bookmarks, browser: browser) { browser.requestAddressFocus() }
                            .privateChrome(browser.isPrivate)
                    } else {
                        webView(for: tab)
                    }
                }
                .clipShape(pageShape)
                .overlay {
                    if !compactPage {
                        pageShape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    }
                }
                .padding(.leading, compactPage ? 0 : leadingInset)
                .padding([.trailing, .bottom], compactPage ? 0 : BrowserChrome.edgeInset)
            }
        }
    }

    private func topNavigation(leadingInset: CGFloat, navigationLeading: CGFloat) -> some View {
        VStack(spacing: 0) {
            navigationRow(leading: navigationLeading)

            VStack(spacing: 0) {
                if showsBookmarksBar {
                    BookmarksBar(bookmarks: bookmarks, browser: browser)
                        .padding(.leading, leadingInset - BrowserChrome.edgeInset)
                        .padding(.bottom, 4)
                        .privateChrome(browser.isPrivate)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.18), value: bookmarksBarVisibility)
            .animation(.easeOut(duration: 0.18), value: browser.activeTab?.isNewTab)
        }
    }

    private func navigationRow(leading: CGFloat) -> some View {
        VStack(spacing: 0) {
            if showsCompactTabs { Color.clear.frame(height: compactDragBandHeight) }
            navigationBar(leading: leading)
                .background(alignment: .leading) {
                    if !showsCompactTabs {
                        BrowserWindowDragArea()
                            .frame(width: leading)
                    }
                }
            
            if showsCompactTabs {
                Color.clear.frame(height: compactDragBandHeight)
            }
        }
        .background {
            if showsCompactTabs {
                Color(nsColor: .textBackgroundColor)
            }
        }
        .overlay(alignment: .top) {
            if showsCompactTabs {
                compactWindowDragBand
            }
        }
        .overlay(alignment: .bottom) {
            if showsCompactTabs {
                compactWindowDragBand
            }
        }
        .privateChrome(browser.isPrivate)
    }

    private var usesNativeFullScreenTabs: Bool {
        isFullScreen && !showsFullScreenAddress && tabLayout != .vertical
    }

    private func fullScreenHoverAnchor(_ tabFrames: [UUID: Anchor<CGRect>]) -> some View {
        GeometryReader { geometry in
            if let tab = browser.tab(withID: hoverCardTabID), let anchor = tabFrames[tab.id],
               let browserFrame = browser.window?.frame {
                let tabFrame = geometry[anchor]
                let activeWidth = browser.activeTabID.flatMap { tabFrames[$0] }.map { geometry[$0].width }
                let preferredWidth = showsCompactTabs ? (activeWidth ?? tabFrame.width) : TabHoverCard.defaultWidth
                let width = min(preferredWidth, browserFrame.width - 2 * BrowserChrome.edgeInset)
                if width > 0 {
                    FullScreenTabPreview(tabFrame: tabFrame, browserFrame: browserFrame, width: width,
                                         card: AnyView(TabHoverCard(tab: tab, isActive: tab.id == browser.activeTabID,
                                                                    compact: showsCompactTabs, width: width)
                                            // Clip the glass composite inside the transparent preview window.
                                            .clipShape(TabHoverCard.shape(compact: showsCompactTabs))
                                            .privateChrome(browser.isPrivate)))
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func hoverCard(tabFrames: [UUID: Anchor<CGRect>]) -> some View {
        GeometryReader { geometry in
            if !usesNativeFullScreenTabs,
               let tab = browser.tab(withID: hoverCardTabID), let anchor = tabFrames[tab.id] {
                let tabFrame = geometry[anchor]
                let edge = BrowserChrome.edgeInset
                let activeFrame = browser.activeTabID.flatMap { tabFrames[$0] }.map { geometry[$0] }
                let preferredWidth = tabLayout == .compact
                    ? (activeFrame?.width ?? tabFrame.width) : TabHoverCard.defaultWidth
                let leading = tabLayout == .vertical ? tabFrame.maxX + 10 : edge
                let cardWidth = min(preferredWidth, max(0, geometry.size.width - leading - edge))
                let position = tabLayout == .vertical
                    ? CGPoint(x: leading, y: max(edge, min(tabFrame.minY - 4, geometry.size.height - 250)))
                    : CGPoint(x: min(max(tabFrame.minX, edge), geometry.size.width - cardWidth - edge),
                              y: tabFrame.maxY + 6)
                TabHoverCard(tab: tab, isActive: tab.id == browser.activeTabID,
                             compact: tabLayout == .compact, width: cardWidth)
                    .offset(x: position.x, y: position.y)
                    .transition(tabLayout == .vertical ? .opacity.combined(with: .offset(x: -3))
                                                       : .opacity.combined(with: .offset(y: -3)))
            }
        }
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.14), value: hoverCardTabID)
    }

    private func webView(for tab: BrowserTab) -> some View {
        PageHost(content: tab.contentView)
            .overlay {
                if let error = tab.loadError {
                    PageErrorView(error: error, isLoading: tab.isLoading,
                                  otherBrowser: error.kind == .crashed ? OtherBrowsers.installed().first : nil) {
                        tab.retry()
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if !showsCompactTabs {
                    PageLoadingProgress(tab: tab, color: accent.opacity(0.5))
                        .id(tab.id)
                        .padding(.horizontal, 12)
                        .padding(.top, 3)
                }
            }
            .onChange(of: tab.url, initial: true) { _, url in
                if !addressIsFocused {
                    address = url?.absoluteString ?? ""
                }
            }
    }

    private let compactDragBandHeight: CGFloat = 3

    private var windowChromeHeight: CGFloat {
        if showsCompactTabs { return BrowserChrome.navigationBarHeight + 2 * compactDragBandHeight }
        return BrowserChrome.titlebarHeight(for: tabLayout)
    }

    static func handleFindShortcut(_ event: NSEvent, tab: BrowserTab, in window: NSWindow) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let action: NSTextFinder.Action
        switch (modifiers, event.charactersIgnoringModifiers?.lowercased()) {
            case (.command, "f"): action = .showFindInterface
            case (.command, "g"): action = .nextMatch
            case ([.command, .shift], "g"): action = .previousMatch
            case (.command, "e"): action = .setSearchString
            default: return false
        }

        if let web = tab.webView, let inspector = WebInspector.dockedView(for: web),
           let focused = window.firstResponder as? NSView, focused.isDescendant(of: inspector) {
            // Let Web Inspector handle the key before the app's Find in Page menu.
            focused.keyDown(with: event)
        } else if let web = tab.webView, let url = web.url,
                  let focused = window.firstResponder as? NSView,
                  focused === web || focused.isDescendant(of: web),
                  let extensions = tab.browser?.extensions,
                  extensions.loadedContexts.contains(where: {
                      $0.context.baseURL.scheme == url.scheme && $0.context.baseURL.host() == url.host()
                  }) {
            // Extension editors can implement their own find shortcuts in JavaScript.
            focused.keyDown(with: event)
        } else {
            tab.performFind(action)
        }
        return true
    }

    private static func handleBrowserShortcut(_ event: NSEvent, browser: BrowserModel) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .option, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "f",
           let webView = browser.activeTab?.webView,
           let eventWindow = event.window ?? NSApp.keyWindow,
           eventWindow === browser.window || eventWindow === webView.window {
            if !event.isARepeat { browser.recordFullscreenDisplayIssue() }
            return true
        }

        if (event.window ?? NSApp.keyWindow) === browser.window,
           let window = browser.window, NSApp.keyWindow === window,
           window.attachedSheet == nil, NSApp.modalWindow == nil,
           let tab = browser.activeTab, !tab.isNewTab,
           handleFindShortcut(event, tab: tab, in: window) {
            return true
        }

        guard let key = BrowserCloseCommand.shortcut(event),
              let eventWindow = event.window ?? NSApp.keyWindow else { return false }

        if key == "s", eventWindow === browser.window,
           eventWindow.attachedSheet == nil, NSApp.modalWindow == nil, browser.canSaveActivePage {
            guard !event.isARepeat else { return true }
            if let web = browser.activeTab?.webView, let focused = eventWindow.firstResponder as? NSView,
               focused === web || focused.isDescendant(of: web) {
                focused.keyDown(with: event)
            } else {
                browser.saveActivePage()
            }
            return true
        }
        if key == "w" {
            guard eventWindow === browser.window || eventWindow === browser.activeTab?.webView?.window else {
                return false
            }
            guard NSApp.keyWindow === eventWindow else { return true }
            BrowserCloseCommand.shared.perform(in: eventWindow, browser: browser, event: event)
            return true
        }
        guard key == "z",
              eventWindow === browser.window, eventWindow.attachedSheet == nil,
              NSApp.modalWindow == nil, browser.canReopenClosedTab,
              eventWindow.firstResponder?.undoManager?.canUndo != true,
              eventWindow.undoManager?.canUndo != true else { return false }
        if !event.isARepeat { browser.reopenClosedTab() }
        return true
    }

    private var compactWindowDragBand: some View {
        BrowserWindowDragArea(sharedRestoreFrame: $compactRestoreFrame)
            .frame(maxWidth: .infinity)
            .frame(height: compactDragBandHeight
                   + (BrowserChrome.navigationBarHeight - BrowserChrome.compactBandHeight) / 2)
    }

    private func navigationBar(leading: CGFloat) -> some View {
        let rowLayout = showsCompactTabs
            ? AnyLayout(CenteredNavigationLayout(preferredTabStripWidth: preferredTabStripWidth))
            : AnyLayout(HStackLayout(spacing: tabLayout == .compact ? 3 : 6))

        return rowLayout {
            HStack(spacing: tabLayout == .compact ? 3 : 6) {
                navigationButtons
                if browser.isPrivate {
                    privateLabel
                } else {
                    ProfileMenu(profiles: profiles, current: profile, showsHelp: !usesNativeFullScreenTabs)
                }
            }
            .padding(.leading, showsCompactTabs ? leading : 0)
            .anchorPreference(key: CompactNavigationFrames.self, value: .bounds) { [.leading: $0] }

            if showsCompactTabs {
                TabStrip(browser: browser, layout: .compact, isFullScreen: isFullScreen,
                         hoverCardTabID: $hoverCardTabID,
                         compactAddressBar: isEditingCompactAddress ? AnyView(addressBar(compact: true)) : nil,
                         addressSuggestion: previewedAddressSuggestion)
            } else {
                addressBar(compact: false)
            }

            HStack(spacing: tabLayout == .compact ? 3 : 6) {
                if showsCompactTabs {
                    HStack(spacing: 2) { addressActions }
                }
                if browser.extensions?.installed.isEmpty == false || !browser.downloads.items.isEmpty {
                    HStack(spacing: 2) {
                        if let extensions = browser.extensions, !extensions.installed.isEmpty {
                            ExtensionToolbar(store: extensions, browser: browser)
                        }
                        if !browser.downloads.items.isEmpty {
                            DownloadsButton(downloads: browser.downloads)
                                .transition(.opacity.combined(with: .scale(scale: 0.8)))
                        }
                    }
                    .padding(2)
                    .glassEffect(.regular, in: Capsule())
                }
            }
            .padding(.trailing, showsCompactTabs ? 5 : 0)
            .fixedSize(horizontal: true, vertical: false)
            .anchorPreference(key: CompactNavigationFrames.self, value: .bounds) { [.trailing: $0] }
        }
        .overlayPreferenceValue(CompactNavigationFrames.self) { frames in
            if showsCompactTabs, !isFullScreen,
               let leading = frames[.leading], let tabs = frames[.tabs], let trailing = frames[.trailing] {
                GeometryReader { geometry in
                    let band = geometry[tabs]
                    compactDragGap(from: geometry[leading].maxX, to: band.minX, height: geometry.size.height)
                    compactDragGap(from: band.maxX, to: geometry[trailing].minX, height: geometry.size.height)
                }
            }
        }
        .padding(.leading, showsCompactTabs ? 0 : leading)
        .padding(.trailing, showsCompactTabs ? 0 : tabLayout == .compact ? 5 : BrowserChrome.edgeInset)
        .frame(height: BrowserChrome.navigationBarHeight)
        .animation(.snappy(duration: 0.2), value: browser.downloads.items.isEmpty)
    }

    @ViewBuilder
    private func compactDragGap(from start: CGFloat, to end: CGFloat, height: CGFloat) -> some View {
        if end > start {
            BrowserWindowDragArea(sharedRestoreFrame: $compactRestoreFrame)
                .frame(width: end - start, height: height)
                .offset(x: start)
        }
    }

    @ViewBuilder
    private var navigationButtons: some View {
        let tab = browser.activeTab
        let isLoading = tab?.isLoading == true

        if tabLayout == .compact {
            if let tab, tab.canNavigateBack || tab.canGoForward {
                HStack(spacing: 0) {
                    if tab.canNavigateBack {
                        compactHistoryButton("chevron.left", help: String(localized: "Back (⌘[)"),
                                             history: Array(tab.backList.reversed())) { browser.goBack() }
                    }
                    if tab.canGoForward {
                        compactHistoryButton("chevron.right", help: String(localized: "Forward (⌘])"),
                                             history: tab.forwardList) { browser.goForward() }
                    }
                }
                .padding(3)
                .glassEffect(.regular, in: Capsule())
                .overlay { Capsule().strokeBorder(.primary.opacity(0.10), lineWidth: 0.5).allowsHitTesting(false) }
                .tint(nil)
            }
        } else {
            HStack(spacing: 0) {
                Button { browser.goBack() } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!(tab?.canNavigateBack ?? false))
                .help("Back (⌘[)")
                .contextMenu {
                    historyMenu(for: Array((tab?.backList ?? []).reversed()))
                }

                Button { browser.goForward() } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(!(tab?.canGoForward ?? false))
                .help("Forward (⌘])")
                .contextMenu {
                    historyMenu(for: tab?.forwardList ?? [])
                }

                Button {
                    if isLoading { browser.stopLoading() } else { browser.reload() }
                } label: {
                    Image(systemName: isLoading ? "xmark" : "arrow.clockwise")
                        .contentTransition(.symbolEffect(.replace))
                }
                .disabled(tab?.isNewTab ?? true)
                .help(isLoading ? "Stop Loading" : "Reload (⌘R)")
            }
            .buttonStyle(ChromeIconButtonStyle(size: 30))
            .padding(2)
            .background(Color.primary.opacity(0.035),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private var preferredTabStripWidth: CGFloat {
        let layout = CompactTabLayout.make(for: browser, width: .infinity)
        return layout.fixedWidth + layout.contentWidth + 2 * CompactTabLayout.inset
    }

    private struct CenteredNavigationLayout: Layout {
        let preferredTabStripWidth: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let idealWidth = subviews.reduce(CGFloat.zero) { $0 + $1.sizeThatFits(.unspecified).width }
            return CGSize(width: proposal.width ?? idealWidth + 6, height: BrowserChrome.navigationBarHeight)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            guard subviews.count == 3 else { return }
            let leading = subviews[0].sizeThatFits(.unspecified).width
            let trailing = subviews[2].sizeThatFits(.unspecified).width
            let symmetricInset = max(leading, trailing) + 3
            // Balance the side insets only while the full tab strip fits between them.
            let centered = bounds.width - 2 * symmetricInset >= preferredTabStripWidth
            let start = centered ? symmetricInset : leading + 3
            let end = centered ? symmetricInset : trailing + 3
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
            subviews[1].place(at: CGPoint(x: bounds.minX + start, y: bounds.midY), anchor: .leading,
                              proposal: ProposedViewSize(width: max(0, bounds.width - start - end), height: bounds.height))
            subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
        }
    }

    private func compactHistoryButton(_ symbol: String, help: String, history: [WKBackForwardListItem],
                                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
        }
        .buttonStyle(CompactHistoryButtonStyle())
        .help(usesNativeFullScreenTabs ? "" : help)
        .accessibilityLabel(symbol == "chevron.left" ? "Back" : "Forward")
        .contextMenu { historyMenu(for: history) }
    }

    private struct CompactHistoryButtonStyle: ButtonStyle {
        @State private var isHovered = false

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .foregroundStyle(.primary)
                .frame(width: 32, height: 30)
                .background(.primary.opacity(configuration.isPressed ? 0.13 : isHovered ? 0.07 : 0),
                            in: Capsule())
                .contentShape(Capsule())
                .onHover { isHovered = $0 }
        }
    }

    private var previewedAddressSuggestion: AddressSuggestion? {
        guard let selectedSuggestion, suggestions.indices.contains(selectedSuggestion) else { return nil }
        return suggestions[selectedSuggestion]
    }

    private func addressBar(compact: Bool) -> some View {
        HStack(spacing: 7) {
            if !compact {
                Group {
                    if let suggestion = previewedAddressSuggestion {
                        suggestion.addressIcon
                    } else {
                        Image(systemName: browser.activeTab?.isSecure == true ? "lock.fill" : "magnifyingglass")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 14)
                .accessibilityHidden(true)
            }
            AddressField(text: $address, isFocused: $addressIsFocused, completionStart: completionStart,
                         focusRequest: browser.addressFocusRequest, blurRequest: addressBlurRequest,
                         edit: editAddress, perform: performAddressCommand, focusOnMount: compact || showsFullScreenAddress)
            if !compact { addressActions }
        }
        .padding(.leading, compact ? 0 : 11)
        .padding(.trailing, 4)
        .frame(height: compact ? BrowserChrome.compactTabHeight - 8 : 34)
        .background(Color.primary.opacity(compact ? 0 : 0.065),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(!compact && addressIsFocused ? accent.opacity(0.7) : Color.clear, lineWidth: 1)
        }
        .anchorPreference(key: AddressBarFrameKey.self, value: .bounds) { $0 }
    }

    @ViewBuilder
    private var addressActions: some View {
        if tabLayout != .compact { zoomButton }
        compatibilityButton
        chromeWebStoreButton
        passwordButton
        if tabLayout != .compact {
            trackerBlockingButton
            bookmarkButton
        }
    }

    /// Shows that the page's site is told it's in another browser, and changes or resets that.
    @ViewBuilder
    private var compatibilityButton: some View {
        if let tab = browser.activeTab, !tab.isNewTab, case let identity = browser.compatibility.identity(for: tab.url),
           identity != .safari {
            Menu {
                ForEach(BrowserIdentity.allCases) { option in
                    Button {
                        browser.compatibility.setIdentity(option, for: tab.url)
                        browser.reloadTab(tab.id)
                    } label: {
                        if option == identity { Label(option.title, systemImage: "checkmark") } else { Text(option.title) }
                    }
                }
            } label: {
                Text(identity.shortTitle)
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 6)
                    .frame(height: 20)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(.secondary)
            .disabled(browser.isPrivate)
            .help("This site is told it’s in \(identity.shortTitle)")
        }
    }

    /// On a Chrome Web Store page, offers to add the extension it shows.
    @ViewBuilder
    private var chromeWebStoreButton: some View {
        if let extensions = browser.extensions, let storeID = ChromeWebStore.extensionID(from: browser.activeTab?.url) {
            ChromeWebStoreButton(store: extensions, storeID: storeID, window: browser.window)
        }
    }

    @ViewBuilder
    private var zoomButton: some View {
        if let tab = browser.activeTab, !tab.isNewTab, tab.pageZoom != 1 {
            Button { browser.resetZoom() } label: {
                Text(tab.pageZoom, format: .percent.precision(.fractionLength(0)))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .padding(.horizontal, 6)
                    .frame(height: 20)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Reset Zoom (⌘0)")
            .accessibilityLabel("Zoom \(Int((tab.pageZoom * 100).rounded())) percent, reset")
        }
    }

    /// Names the profile that opened the window once there's more than one, though the window belongs to none.
    private var privateLabel: some View {
        let opener = browser.openerProfileID != nil && profiles.profiles.count > 1 ? profile.displayName : nil

        return Label(opener.map { String(localized: "Private · \($0)") } ?? String(localized: "Private"), systemImage: "eyeglasses")
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(accent)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .help(opener.map { String(localized: "Private Window, opened from \($0): history, cookies, and website data aren’t kept after it closes") }
                  ?? String(localized: "Private Window: history, cookies, and website data aren’t kept after it closes"))
            .accessibilityLabel(opener.map { String(localized: "Private Window, opened from \($0)") } ?? String(localized: "Private Window"))
    }

    /// Shows whether trackers are blocked on the page's site, and turns blocking off for the site. A private window
    /// shows the state without changing it, since the change would be kept after it closes.
    @ViewBuilder
    private var trackerBlockingButton: some View {
        if contentBlocker.isEnabled, let tab = browser.activeTab, !tab.isNewTab, let host = tab.host,
           ["http", "https"].contains(tab.url?.scheme?.lowercased() ?? "") {
            let isBlocking = contentBlocker.isBlocking(on: host)
            let site = ContentBlocker.site(host)
            Menu {
                Text(isBlocking ? "Trackers are blocked on \(site)" : "Tracker blocking is off for \(site)")
                Button(isBlocking ? "Turn Off Blocking for This Site" : "Turn On Blocking for This Site") {
                    Task {
                        await contentBlocker.setBlocking(!isBlocking, on: host)
                        tab.reload()
                    }
                }
                .disabled(browser.isPrivate)
            } label: {
                Image(systemName: isBlocking ? "shield.lefthalf.filled" : "shield.slash")
                    .foregroundStyle(isBlocking ? Color.secondary : Color.orange)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(ChromeIconButtonStyle(size: 26))
            .fixedSize()
            .help(isBlocking ? "Trackers Blocked" : "Tracker Blocking Off for This Site")
            .accessibilityLabel(isBlocking ? "Trackers blocked" : "Tracker blocking off")
        }
    }

    /// Offers the passwords saved for exactly the page's origin, once the page shows a password field.
    @ViewBuilder
    private var passwordButton: some View {
        if let tab = browser.activeTab, !tab.isNewTab, tab.hasPasswordFields, let passwords = browser.passwords {
            let accounts = passwords.passwords(for: PasswordOrigin(url: tab.url))
            if !accounts.isEmpty {
                Menu {
                    ForEach(accounts) { account in
                        Button(account.username.isEmpty ? "Fill Password" : "Fill “\(account.username)”") {
                            Task { await PasswordAutofill.fill(account, in: tab, from: passwords) }
                        }
                    }
                    Divider()
                    Button("Show Passwords…") { openSettings() }
                } label: {
                    Image(systemName: "key.fill")
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(ChromeIconButtonStyle(size: 26))
                .fixedSize()
                .help("Fill Saved Password")
                .accessibilityLabel("Fill saved password")
            }
        }
    }

    @ViewBuilder
    private var bookmarkButton: some View {
        if let tab = browser.activeTab, !tab.isNewTab, let url = tab.url {
            let isBookmarked = bookmarks.isBookmarked(url)
            Button { browser.isEditingBookmark = true } label: {
                Image(systemName: isBookmarked ? "star.fill" : "star")
                    .foregroundStyle(isBookmarked ? Color.yellow : Color.secondary)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(ChromeIconButtonStyle(size: 26))
            .help(isBookmarked ? "Edit Bookmark (⌘D)" : "Bookmark This Page (⌘D)")
            .accessibilityLabel(isBookmarked ? "Edit Bookmark" : "Bookmark This Page")
            .popover(isPresented: $browser.isEditingBookmark, arrowEdge: .bottom) {
                BookmarkEditor(bookmarks: bookmarks, title: tab.pageTitle, url: url) {
                    browser.isEditingBookmark = false
                }
            }
        }
    }

    @ViewBuilder
    private func historyMenu(for items: [WKBackForwardListItem]) -> some View {
        ForEach(items.prefix(15), id: \.self) { item in
            Button(item.title.flatMap { $0.isEmpty ? nil : $0 } ?? item.url.absoluteString) {
                browser.go(to: item)
            }
        }
    }
}

struct PageLoadingProgress: View {
    let tab: BrowserTab
    let color: Color

    @State private var isVisible = false
    @State private var progress = 0.0

    var body: some View {
        GeometryReader { geometry in
            Capsule()
                .fill(color)
                .frame(width: min(geometry.size.width, max(2, geometry.size.width * progress)))
        }
        .frame(height: 2)
        .opacity(isVisible ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: tab.estimatedProgress) { _, estimate in
            guard tab.isLoading, isVisible else { return }
            
            withAnimation(.easeOut(duration: 0.18)) {
                progress = max(progress, min(estimate, 0.95))
            }
        }
        .task(id: tab.isLoading) {
            if tab.isLoading {
                let estimate = tab.estimatedProgress
                var reset = Transaction(animation: nil)
                reset.disablesAnimations = true
                withTransaction(reset) {
                    progress = estimate < 1 ? min(estimate, 0.2) : 0
                    isVisible = true
                }
            } else if isVisible {
                withAnimation(.easeOut(duration: 0.05)) {
                    progress = 1
                }
                
                // Let the bar reach its full width and briefly hold before fading.
                do {
                    try await Task.sleep(for: .milliseconds(90))
                } catch {
                    return
                }

                guard !Task.isCancelled, !tab.isLoading else { return }
                
                withAnimation(.easeOut(duration: 0.10)) {
                    isVisible = false
                }
            }
        }
    }
}

/// Give editors the real key event. Only fall back to Save Page after DOM dispatch finishes.
@MainActor
final class PageSaveShortcut: NSObject, WKScriptMessageHandler {
    private weak var browser: BrowserModel?

    static func install(in controller: WKUserContentController, browser: BrowserModel) {
        let handler = PageSaveShortcut()
        handler.browser = browser
        let world = WKContentWorld.world(name: "Browser.PageSave")
        controller.add(handler, contentWorld: world, name: "savePage")
        controller.addUserScript(WKUserScript(source: """
            window.addEventListener("keydown", event => {
                if (!event.isTrusted || event.repeat || !event.metaKey || event.ctrlKey ||
                    event.altKey || event.shiftKey || event.key.toLowerCase() !== "s") return;
                setTimeout(() => {
                    if (!event.defaultPrevented) window.webkit.messageHandlers.savePage.postMessage(null);
                }, 0);
            }, true);
            """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let browser, let web = message.webView, web === browser.activeTab?.webView,
              let window = web.window, window.isKeyWindow else { return }
        browser.saveActivePage()
    }
}

import AppKit
import SwiftUI
import SystemConfiguration
import UniformTypeIdentifiers
import WebKit

@main
struct BrowserApp: App {
    static let windowID = "browser"
    static let privateWindowID = "private"
    static let bookmarksWindowID = "bookmarks"

    @NSApplicationDelegateAdaptor(BrowserAppDelegate.self) private var appDelegate
    @State private var downloads = DownloadManager()
    @State private var session: SessionStore
    @State private var profiles: ProfileStore

    /// Unit tests run inside the app, which then shouldn't reopen or overwrite the user's windows, profiles, and
    /// history.
    init() {
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let session = SessionStore(file: isRunningTests ? nil : .applicationSupport(named: "Session.plist"),
                                   restoresWindows: SessionPreferences.restoresWindows)
        _session = State(initialValue: session)
        let sync = isRunningTests ? nil : CloudSync(directory: StoreFile.applicationSupportDirectory,
                                                    deviceName: SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac",
                                                    platform: "Mac")
        let profiles = ProfileStore(session: session, services: isRunningTests ? .inMemory : .live, sync: sync)
        _profiles = State(initialValue: profiles)
        BrowserCloseCommand.shared.install(profiles: profiles)
    }

    var body: some Scene {
        WindowGroup(id: Self.windowID, for: ProfileWindowRequest.self) { $request in
            BrowserWindow(profiles: profiles, downloads: downloads, session: session, request: request)
                .frame(minWidth: 680, minHeight: 440)
                // Keep Launch Services events in a window the tab router can reuse.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified)
        // The session store reopens the windows with their tabs, so the system doesn't reopen them too.
        .restorationBehavior(.disabled)
        .commands {
            BrowserCommands(profiles: profiles, session: session, updater: .shared)
        }

        // A private window joins neither history nor the session, and isn't reopened.
        WindowGroup("Private Window", id: Self.privateWindowID, for: ProfileWindowRequest.self) { $request in
            BrowserWindow(profiles: profiles, downloads: downloads, session: nil, request: request, isPrivate: true)
                .frame(minWidth: 680, minHeight: 440)
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified)
        .handlesExternalEvents(matching: [])
        .restorationBehavior(.disabled)

        // One window per profile, which a second request brings to the front.
        WindowGroup("Bookmarks", id: Self.bookmarksWindowID, for: UUID.self) { $profileID in
            ManageBookmarksWindow(profiles: profiles, profileID: profileID ?? profiles.defaultProfileID)
                .background(AuxiliaryWindowMarker())
        }
        .handlesExternalEvents(matching: [])
        .restorationBehavior(.disabled)
        .defaultSize(width: 720, height: 520)

        Settings {
            SettingsView(profiles: profiles, passkeys: .shared, updater: .shared, downloads: downloads)
                .background(AuxiliaryWindowMarker())
        }
    }
}

private struct BrowserModelKey: FocusedValueKey {
    typealias Value = BrowserModel
}

extension FocusedValues {
    var browserModel: BrowserModel? {
        get { self[BrowserModelKey.self] }
        set { self[BrowserModelKey.self] = newValue }
    }
}

private struct BrowserCommands: Commands {
    let profiles: ProfileStore
    let session: SessionStore
    let updater: AppUpdater
    @FocusedValue(\.browserModel) private var browser
    @Environment(\.openWindow) private var openWindow
    @AppStorage(BookmarksBarVisibility.storageKey) private var bookmarksBarVisibility = BookmarksBarVisibility.always
    @AppStorage(TabLayout.storageKey) private var tabLayout = TabLayout.compact

    /// The focused window's profile, or the one that opened it if it's private, or else the default profile.
    private var profile: ProfileData {
        profiles.data(for: browser?.profileID ?? browser?.openerProfileID)
    }

    private var bookmarks: BookmarkStore {
        browser?.bookmarks ?? profile.bookmarks
    }

    private var history: HistoryStore {
        profile.history
    }

    private func newWindow(in profileID: UUID?) {
        openWindow(id: BrowserApp.windowID,
                   value: ProfileWindowRequest(profileID: profileID ?? profiles.defaultProfileID))
    }

    private var bookmarkableTab: BrowserTab? {
        guard let tab = browser?.activeTab, !tab.isNewTab, tab.url != nil else { return nil }
        return tab
    }

    /// What the active page's site is told about the browser. Changing it reloads the page to tell it again.
    private var siteIdentity: Binding<BrowserIdentity> {
        Binding {
            browser?.compatibility.identity(for: pageTab?.url) ?? .safari
        } set: { identity in
            guard let browser, let tab = pageTab else { return }
            browser.compatibility.setIdentity(identity, for: tab.url)
            browser.reloadTab(tab.id)
        }
    }

    private var pageTab: BrowserTab? {
        guard let tab = browser?.activeTab, !tab.isNewTab else { return nil }
        return tab
    }

    var body: some Commands {
        if updater.isAvailable {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            }
        }
        CommandGroup(replacing: .newItem) {
            Button("New Window") { newWindow(in: profile.id) }
                .keyboardShortcut("n", modifiers: .command)
            Menu("New Window in Profile") {
                // The first nine profiles have shortcuts, like tabs do.
                ForEach(Array(profiles.profiles.prefix(9).enumerated()), id: \.element.id) { index, profile in
                    Button(profile.displayName) { newWindow(in: profile.id) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command, .option])
                }
                ForEach(profiles.profiles.dropFirst(9)) { profile in
                    Button(profile.displayName) { newWindow(in: profile.id) }
                }
            }
            Button("New Private Window") {
                openWindow(id: BrowserApp.privateWindowID, value: ProfileWindowRequest(profileID: profile.id))
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("New Tab") { browser?.addTab() }
                .keyboardShortcut("t", modifiers: .command)
        }
        CommandGroup(replacing: .importExport) {
            Button("Import From Browser…") { browser?.isShowingImport = true }
                .disabled(browser == nil)
        }
        CommandGroup(after: .saveItem) {
            Button("Save Page As…") { browser?.saveActivePage() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(browser?.canSaveActivePage != true)
        }
        CommandGroup(replacing: .printItem) {
            Button("Print…") { browser?.printActivePage() }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(pageTab?.webView == nil)
        }
        TextEditingCommands()
        CommandGroup(after: .textEditing) {
            Menu("Find in Page") {
                Button("Find…") { browser?.showFindBar() }
                    .keyboardShortcut("f", modifiers: .command)
                Button("Find Next") { browser?.findNext() }
                    .keyboardShortcut("g", modifiers: .command)
                Button("Find Previous") { browser?.findNext(backwards: true) }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                Button("Use Selection for Find") { browser?.useSelectionForFind() }
                    .keyboardShortcut("e", modifiers: .command)
            }
            .disabled(pageTab == nil)
        }
        CommandMenu("Tabs") {
            Button("Next Tab") { browser?.switchTab(by: 1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { browser?.switchTab(by: -1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Button("Cycle to Next Tab") { browser?.switchTab(by: 1) }
                .keyboardShortcut(.tab, modifiers: .control)
            Button("Cycle to Previous Tab") { browser?.switchTab(by: -1) }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])

            Divider()

            ForEach(1...8, id: \.self) { number in
                Button("Select Tab \(number)") { browser?.selectTab(at: number - 1) }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
            }
            Button("Select Last Tab") { browser?.selectLastTab() }
                .keyboardShortcut("9", modifiers: .command)

            Divider()

            Button(browser?.activeTab?.isPinned == true ? "Unpin Tab" : "Pin Tab") {
                guard let browser, let tab = browser.activeTab else { return }
                browser.setPinned(!tab.isPinned, for: tab.id)
            }
            .disabled(browser?.activeTab == nil)
        }
        CommandGroup(after: .toolbar) {
            Button("Open Location") { browser?.requestAddressFocus() }
                .keyboardShortcut("l", modifiers: .command)
            Button("Reload Page") { browser?.reload() }
                .keyboardShortcut("r", modifiers: .command)
            Divider()
            Button("Actual Size") { browser?.resetZoom() }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(pageTab.map { $0.pageZoom == 1 } ?? true)
            Button("Zoom In") { browser?.zoomIn() }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(!(browser?.canZoom ?? false))
            Button("Zoom Out") { browser?.zoomOut() }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(!(browser?.canZoom ?? false))
            Divider()
            Picker("Website Compatibility", selection: siteIdentity) {
                ForEach(BrowserIdentity.allCases) { identity in
                    Text(identity.title).tag(identity)
                }
            }
            .disabled(browser?.isPrivate != false || SiteCompatibility.site(of: pageTab?.url) == nil)
            Menu("Open Page In") {
                ForEach(OtherBrowsers.installed()) { app in
                    Button(app.name) {
                        if let url = pageTab?.url { OtherBrowsers.open(url, in: app) }
                    }
                }
            }
            .disabled(pageTab?.url == nil)
        }
        CommandGroup(after: .sidebar) {
            Picker("Tab Layout", selection: $tabLayout) {
                ForEach(TabLayout.allCases) { layout in
                    Text(layout.title).tag(layout)
                }
            }
            Divider()
            Picker("Bookmarks Bar", selection: $bookmarksBarVisibility) {
                ForEach(BookmarksBarVisibility.allCases) { visibility in
                    Text(visibility.title).tag(visibility)
                }
            }
            Button(bookmarksBarVisibility == .never ? "Show Bookmarks Bar" : "Hide Bookmarks Bar") {
                bookmarksBarVisibility = bookmarksBarVisibility == .never ? .always : .never
            }
            .keyboardShortcut("b", modifiers: [.command, .shift])
            Divider()
        }
        CommandMenu("History") {
            Button("Back") { browser?.goBack() }
                .keyboardShortcut("[", modifiers: .command)
            Button("Forward") { browser?.goForward() }
                .keyboardShortcut("]", modifiers: .command)
            Divider()
            Button("Reopen All Windows from Last Session") {
                // A private window can't take the restored tabs.
                for profileID in session.reopenLastSession(reusing: browser?.isPrivate == true ? nil : browser) {
                    newWindow(in: profileID)
                }
            }
            .disabled(session.reopenableWindows.isEmpty)

            let recentVisits = history.recentVisits(limit: 15)
            if !recentVisits.isEmpty {
                Divider()
                ForEach(recentVisits) { visit in
                    Button { browser?.open(visit.url) } label: {
                        WebsiteMenuLabel(title: Self.menuTitle(visit.displayTitle), url: visit.url)
                    }
                }
            }

            if let devices = profiles.sync?.otherDevices[profile.id], !devices.isEmpty {
                Divider()
                Menu("Tabs on Other Devices") {
                    ForEach(devices) { device in
                        Section(device.name) {
                            ForEach(device.tabs, id: \.self) { tab in
                                Button {
                                    browser?.open(tab.url, inNewTab: true)
                                } label: {
                                    WebsiteMenuLabel(title: Self.menuTitle(tab.title.isEmpty ? tab.url.absoluteString : tab.title),
                                                     url: tab.url)
                                }
                            }
                        }
                    }
                }
            }

            Divider()
            Button("Show All History") { browser?.showHistory() }
                .keyboardShortcut("y", modifiers: .command)
                .disabled(browser?.history == nil)
            Button("Clear History and Website Data…") { browser?.isShowingClearData = true }
                .disabled(browser == nil)
        }
        CommandMenu("Bookmarks") {
            Button(bookmarks.isBookmarked(bookmarkableTab?.url) ? "Edit Bookmark…" : "Bookmark This Page…") {
                browser?.isEditingBookmark = true
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(bookmarkableTab == nil)
            Button("Manage Bookmarks") {
                openWindow(id: BrowserApp.bookmarksWindowID, value: profile.id)
            }
            .keyboardShortcut("b", modifiers: [.command, .option])

            if !bookmarks.root.isEmpty {
                Divider()
                BookmarkMenuItems(nodes: bookmarks.root, open: { browser?.open($0) },
                                  openAll: { browser?.openInNewTabs($0.map(\.url)) }, offersOpenAll: false)
            }
        }
        CommandMenu("Develop") {
            Button("Record Fullscreen Display Issue") { browser?.recordFullscreenDisplayIssue() }
                .keyboardShortcut("f", modifiers: [.command, .option, .shift])
                .disabled(browser?.activeTab?.webView == nil)
            Button("Show Web Inspector") { browser?.showWebInspector() }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(browser?.activeTab?.isNewTab != false)
        }
    }

    private static func menuTitle(_ title: String) -> String {
        title.count > 60 ? String(title.prefix(59)) + "…" : title
    }
}

@MainActor
enum PageSaveFormat: Int, CaseIterable {
    case source, archive, png

    var title: String {
        switch self {
        case .source: String(localized: "Page Source")
        case .archive: String(localized: "Web Archive")
        case .png: "PNG"
        }
    }

    var type: UTType {
        switch self {
        case .source: .html
        case .archive: UTType(filenameExtension: "webarchive") ?? UTType(exportedAs: "com.apple.webarchive")
        case .png: .png
        }
    }

    func data(from web: WKWebView) async throws -> Data {
        if self == .png {
            let image = try await web.takeSnapshot(configuration: nil)
            guard let tiff = image.tiffRepresentation,
                  let data = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
            else { throw CocoaError(.fileWriteUnknown) }
            return data
        }

        if self == .archive {
            return try await withCheckedThrowingContinuation { continuation in
                web.createWebArchiveData { continuation.resume(with: $0) }
            }
        }

        // Archives serialize the live DOM. Read the original bytes without repeating the request.
        let selector = NSSelectorFromString("_getMainResourceDataWithCompletionHandler:")
        guard web.responds(to: selector) else { throw CocoaError(.featureUnsupported) }
        return try await withCheckedThrowingContinuation { continuation in
            let completion: @convention(block) (NSData?, NSError?) -> Void = { data, error in
                if let data {
                    continuation.resume(returning: data as Data)
                } else {
                    continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown) as NSError)
                }
            }
            web.perform(selector, with: completion)
        }
    }
}

extension BrowserModel {
    var canSaveActivePage: Bool {
        guard let tab = activeTab else { return false }
        return !tab.isNewTab && !tab.isHistory && tab.url != nil && tab.webView != nil
    }

    func saveActivePage() {
        guard canSaveActivePage, let web = activeTab?.webView,
              let host = window ?? web.window, host.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        PageSavePanel().show(for: web, in: host)
    }
}

@MainActor
private final class PageSavePanel: NSObject {
    private let panel = NSSavePanel()
    private let picker = NSPopUpButton()
    private let detail = NSTextField(labelWithString: "")
    private var format: PageSaveFormat = .source

    func show(for web: WKWebView, in window: NSWindow) {
        let title = web.title?.isEmpty == false ? web.title : web.url?.host
        panel.nameFieldStringValue = (title ?? String(localized: "Page")).replacingOccurrences(of: "/", with: "-")
        panel.canCreateDirectories = true
        picker.addItems(withTitles: PageSaveFormat.allCases.map(\.title))
        picker.target = self
        picker.action = #selector(changeFormat)
        let label = NSTextField(labelWithString: String(localized: "Format:"))
        let row = NSStackView(views: [label, picker])
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        picker.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [row, detail])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 76))
        accessory.autoresizingMask = [.width]
        accessory.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: accessory.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: accessory.centerYAnchor)
        ])
        panel.accessoryView = accessory
        changeFormat()
        let originalURL = web.url
        panel.beginSheetModal(for: window) { [self] response in
            guard response == .OK, let destination = panel.url else { return }
            Task {
                do {
                    guard web.url == originalURL else { throw URLError(.cancelled) }
                    let data = try await format.data(from: web)
                    try await Task.detached { try data.write(to: destination, options: .atomic) }.value
                } catch {
                    await NSAlert(error: error).beginSheetModal(for: window)
                }
            }
        }
    }

    @objc private func changeFormat() {
        format = PageSaveFormat(rawValue: picker.indexOfSelectedItem) ?? .source
        detail.stringValue = switch format {
        case .source: String(localized: "Save only the HTML source of this page.")
        case .archive: String(localized: "Save this page with its images and styles.")
        case .png: String(localized: "Save the visible area as a PNG image.")
        }
        panel.allowedContentTypes = [format.type]
    }
}

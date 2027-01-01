import AppKit
import XCTest
@testable import Browser

@MainActor
final class BrowserModelTests: XCTestCase {
    func testHistoryTabReuseUndoAndSessionRestore() throws {
        let browser = BrowserModel(history: HistoryStore(file: nil))
        browser.showHistory()
        let id = try XCTUnwrap(browser.activeTab?.id)
        browser.selectTab(at: 0)
        browser.showHistory()
        XCTAssertEqual(browser.tabs.count, 2)
        XCTAssertEqual(browser.activeTab?.id, id)
        browser.closeActiveTab()
        browser.reopenClosedTab()
        XCTAssertTrue(browser.activeTab?.isHistory == true)
        let data = try PropertyListEncoder().encode(browser.windowSession())
        browser.restoreSession(try PropertyListDecoder().decode(WindowSession.self, from: data))
        XCTAssertTrue(browser.activeTab?.isHistory == true)
        browser.open(URL(string: "about:blank")!)
        XCTAssertFalse(browser.activeTab?.isHistory == true)
    }

    func testNewTabsStartWithoutLoadingAWebsite() {
        let browser = BrowserModel()

        XCTAssertTrue(browser.activeTab?.isNewTab == true)
        XCTAssertNil(browser.activeTab?.url)

        browser.addTab()

        XCTAssertEqual(browser.tabs.count, 2)
        XCTAssertTrue(browser.activeTab?.isNewTab == true)
        XCTAssertNil(browser.activeTab?.url)
    }

    func testNewTabCanOpenBesideAnUnselectedTab() throws {
        let browser = BrowserModel()
        browser.addTab()
        browser.addTab()
        let originalIDs = browser.tabs.map(\.id)

        browser.addTab(after: originalIDs[0])

        let newTab = try XCTUnwrap(browser.activeTab)
        XCTAssertEqual(browser.tabs.map(\.id), [originalIDs[0], newTab.id, originalIDs[1], originalIDs[2]])
        XCTAssertTrue(newTab.isNewTab)
        XCTAssertNil(newTab.url)
    }

    func testTabShortcutsWrapAndSelectByNumber() {
        let browser = BrowserModel()
        browser.addTab()
        browser.addTab()

        browser.switchTab(by: 1)
        XCTAssertEqual(browser.activeTabID, browser.tabs[0].id)

        browser.switchTab(by: -1)
        XCTAssertEqual(browser.activeTabID, browser.tabs[2].id)

        browser.selectTab(at: 1)
        XCTAssertEqual(browser.activeTabID, browser.tabs[1].id)

        browser.selectLastTab()
        XCTAssertEqual(browser.activeTabID, browser.tabs[2].id)
    }

    func testClosingLastBlankTabClosesWindow() {
        let browser = BrowserModel()
        let window = attachWindow(to: browser)

        browser.closeActiveTab()

        XCTAssertFalse(window.isVisible)
    }

    func testOnlyBrowserCommandOwnsCommandW() throws {
        let menu = try XCTUnwrap(NSApp.mainMenu)
        let commands = menu.items.compactMap(\.submenu).flatMap(\.items)
        let closeItems = commands.filter {
            $0.keyEquivalent.lowercased() == "w" && $0.keyEquivalentModifierMask == .command
        }
        XCTAssertEqual(closeItems.count, 1, "Competing shortcuts: \(closeItems)")
        XCTAssertEqual(closeItems.first?.action, #selector(BrowserCloseCommand.closeTabOrWindow(_:)))
        XCTAssertTrue(closeItems.first?.target === BrowserCloseCommand.shared)
        XCTAssertFalse(commands.contains { $0.action == #selector(NSWindow.performClose(_:)) },
                       "SwiftUI's default Close must not compete with Close Tab")
    }

    private func closeKey(in window: NSWindow, at time: TimeInterval, repeating: Bool = false,
                          ignoringModifiers: String = "w") throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: time,
            windowNumber: window.windowNumber, context: nil, characters: "w",
            charactersIgnoringModifiers: ignoringModifiers, isARepeat: repeating, keyCode: 13
        ))
    }

    private func attachWindow(to browser: BrowserModel) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        browser.window = window
        window.orderFront(nil)
        return window
    }

    func testCloseWithMissingOrStaleWindowTargetDoesNothing() throws {
        let command = BrowserCloseCommand()
        let first = BrowserModel()
        first.addTab()
        let second = BrowserModel.makePrivate(downloads: DownloadManager())
        let front = attachWindow(to: first)
        let other = attachWindow(to: second)
        defer {
            front.close()
            other.close()
        }
        let key = try closeKey(in: front, at: 1)
        command.perform(in: front, browser: nil, event: nil)
        command.perform(in: front, browser: second, event: key)
        command.perform(in: other, browser: second, event: key)
        XCTAssertTrue(front.isVisible)
        XCTAssertTrue(other.isVisible)
        XCTAssertEqual(first.tabs.count, 2)
        XCTAssertEqual(second.tabs.count, 1)
    }

    func testUndoKeyCannotBeMisreadAsCloseWhenInputSourceChanges() throws {
        let undo = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 1,
            windowNumber: 0, context: nil, characters: "z",
            charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 6
        ))
        XCTAssertEqual(BrowserCloseCommand.shortcut(undo), "z")
    }

    func testSameKeyCannotCloseLastTabViaSecondRoute() throws {
        let command = BrowserCloseCommand()
        let browser = BrowserModel()
        browser.addTab()
        let window = attachWindow(to: browser)
        defer { window.close() }
        let key = try closeKey(in: window, at: 1, ignoringModifiers: "て")
        XCTAssertEqual(BrowserCloseCommand.shortcut(key), "w")
        command.perform(in: window, browser: browser, event: key)
        command.perform(in: window, browser: browser, event: key)
        XCTAssertTrue(command.interceptNativeClose(key, browser: browser))
        XCTAssertEqual(browser.tabs.count, 1)
        XCTAssertTrue(window.isVisible)
        let next = try closeKey(in: window, at: 1.01)
        command.perform(in: window, browser: browser, event: next)
        XCTAssertFalse(window.isVisible)
    }

    func testNativeCloseShortcutKeepsWindowWithRemainingTabs() throws {
        let command = BrowserCloseCommand()
        let browser = BrowserModel()
        browser.addTab()
        let window = attachWindow(to: browser)
        let delegate = BrowserWindowCloseDelegate()
        window.delegate = delegate
        defer { window.close() }

        let key = try closeKey(in: window, at: 1)
        delegate.handleClose = { command.interceptNativeClose(key, browser: browser) }

        window.performClose(nil)
        XCTAssertEqual(browser.tabs.count, 1)
        XCTAssertTrue(window.isVisible)

        let repeatKey = try closeKey(in: window, at: 2, repeating: true)
        delegate.handleClose = { command.interceptNativeClose(repeatKey, browser: browser) }
        window.performClose(nil)
        XCTAssertTrue(window.isVisible)

        let next = try closeKey(in: window, at: 3)
        delegate.handleClose = { command.interceptNativeClose(next, browser: browser) }
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
    }

    func testReopenClosedBlankTab() {
        let browser = BrowserModel()
        browser.addTab()
        let closedID = browser.activeTabID
        browser.closeActiveTab()

        browser.reopenClosedTab()

        XCTAssertEqual(browser.tabs.count, 2)
        XCTAssertNotEqual(browser.activeTabID, closedID)
        XCTAssertTrue(browser.activeTab?.isNewTab == true)
    }

    func testMoveTabReordersInBothDirections() {
        let browser = BrowserModel()
        browser.addTab()
        browser.addTab()
        let ids = browser.tabs.map(\.id)

        browser.moveTab(ids[0], to: 2)
        XCTAssertEqual(browser.tabs.map(\.id), [ids[1], ids[2], ids[0]])

        browser.moveTab(ids[0], to: 0)
        XCTAssertEqual(browser.tabs.map(\.id), ids)
    }

    func testCloseOtherTabsKeepsAndSelectsTheTab() {
        let browser = BrowserModel()
        browser.addTab()
        browser.addTab()
        let keptID = browser.tabs[1].id

        browser.closeOtherTabs(than: keptID)

        XCTAssertEqual(browser.tabs.map(\.id), [keptID])
        XCTAssertEqual(browser.activeTabID, keptID)
        XCTAssertTrue(browser.canReopenClosedTab)
    }

    func testReopenOtherTabsRestoresTheWholeGroupInOrder() throws {
        let browser = BrowserModel()
        for _ in 0..<14 { browser.addTab() }
        let pinned = browser.tabs[0].id
        browser.setPinned(true, for: pinned)
        let kept = browser.tabs[6].id
        browser.closeTab(try XCTUnwrap(browser.tabs.last).id)

        browser.closeOtherTabs(than: kept)
        XCTAssertEqual(browser.tabs.map(\.id), [pinned, kept])
        browser.reopenClosedTab()

        XCTAssertEqual(browser.tabs.count, 14)
        XCTAssertEqual(browser.tabs[0].id, pinned)
        XCTAssertEqual(browser.tabs[6].id, kept)
        XCTAssertEqual(browser.activeTabID, kept)
        XCTAssertTrue(browser.canReopenClosedTab)

        browser.reopenClosedTab()
        XCTAssertEqual(browser.tabs.count, 15)
        XCTAssertFalse(browser.canReopenClosedTab)
    }

    func testCloseTabsToTheRightMovesSelectionWhenActiveTabCloses() {
        let browser = BrowserModel()
        browser.addTab()
        browser.addTab()
        let ids = browser.tabs.map(\.id)

        browser.closeTabs(after: ids[0])

        XCTAssertEqual(browser.tabs.map(\.id), [ids[0]])
        XCTAssertEqual(browser.activeTabID, ids[0])
    }

    func testDuplicateTabInsertsNextToOriginal() {
        let browser = BrowserModel()
        browser.addTab()
        let originalID = browser.tabs[0].id

        browser.duplicateTab(originalID)

        XCTAssertEqual(browser.tabs.count, 3)
        XCTAssertEqual(browser.tabs[0].id, originalID)
        XCTAssertEqual(browser.activeTabID, browser.tabs[1].id)
    }

    func testOpenInNewTabKeepsCurrentTab() {
        let browser = BrowserModel()
        let firstID = browser.activeTabID

        browser.open(URL(string: "https://swift.org")!, inNewTab: true)

        XCTAssertEqual(browser.tabs.count, 2)
        XCTAssertEqual(browser.tabs[0].id, firstID)
        XCTAssertEqual(browser.activeTabID, browser.tabs[1].id)
        XCTAssertFalse(browser.activeTab?.isNewTab ?? true)
    }
}

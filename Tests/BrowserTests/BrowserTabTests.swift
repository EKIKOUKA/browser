import WebKit
import XCTest
@testable import Browser

@MainActor
final class BrowserTabTests: XCTestCase {
    private func page(titled title: String) -> URL {
        URL(string: "data:text/html,<title>\(title)</title>")!
    }

    func testTabMirrorsWebViewStateAndHistory() async throws {
        let browser = BrowserModel()
        let tab = try XCTUnwrap(browser.activeTab)

        browser.open(page(titled: "First"))
        try await waitUntil { !tab.isLoading && tab.pageTitle == "First" }
        XCTAssertEqual(tab.url, page(titled: "First"))
        XCTAssertFalse(tab.isNewTab)
        XCTAssertFalse(tab.canGoBack)

        browser.open(page(titled: "Second"))
        try await waitUntil { !tab.isLoading && tab.pageTitle == "Second" }
        XCTAssertTrue(tab.canGoBack)
        XCTAssertEqual(tab.backList.map(\.url), [page(titled: "First")])
        XCTAssertEqual(tab.estimatedProgress, 1)

        browser.goBack()
        try await waitUntil { tab.pageTitle == "First" && tab.canGoForward }
        XCTAssertEqual(tab.forwardList.map(\.url), [page(titled: "Second")])
        XCTAssertTrue(tab.backList.isEmpty)
    }

    func testReopenedTabRestoresItsHistory() async throws {
        let browser = BrowserModel()
        let tab = try XCTUnwrap(browser.activeTab)
        browser.open(page(titled: "First"))
        try await waitUntil { !tab.isLoading && tab.pageTitle == "First" }
        browser.open(page(titled: "Second"))
        try await waitUntil { !tab.isLoading && tab.pageTitle == "Second" }

        browser.closeTab(tab.id)
        browser.reopenClosedTab()

        let reopened = try XCTUnwrap(browser.activeTab)
        XCTAssertFalse(reopened.isNewTab)
        try await waitUntil { reopened.pageTitle == "Second" && reopened.canGoBack }
    }

    func testPopUpsOpenAsSelectedTabsNextToTheirOpener() async throws {
        let browser = BrowserModel()
        let opener = try XCTUnwrap(browser.activeTab)
        browser.addTab()
        let lastTabID = browser.activeTabID
        browser.activeTabID = opener.id
        browser.open(page(titled: "Opener"))
        try await waitUntil { !opener.isLoading && opener.pageTitle == "Opener" }

        _ = try await opener.webView?.evaluateJavaScript("window.popup = window.open('about:blank'); 0")

        try await waitUntil { browser.tabs.count == 3 }
        let popUp = browser.tabs[1]
        XCTAssertEqual(browser.activeTabID, popUp.id)
        XCTAssertEqual(browser.tabs.last?.id, lastTabID)
        XCTAssertFalse(popUp.isNewTab)
        let hasOpener = try await popUp.webView?.evaluateJavaScript("window.opener !== null") as? Bool
        XCTAssertEqual(hasOpener, true)

        _ = try await opener.webView?.evaluateJavaScript("window.popup.close(); 0")
        try await waitUntil { browser.tabs.count == 2 }
        XCTAssertNil(browser.tab(withID: popUp.id))
    }

    func testChildTabsKeepTheOrderTheyWereOpenedIn() throws {
        let browser = BrowserModel()
        let opener = try XCTUnwrap(browser.activeTab)
        browser.addTab()
        let otherID = browser.activeTabID

        let first = browser.openChildTab(of: opener, loading: URLRequest(url: page(titled: "A")), select: false)
        let second = browser.openChildTab(of: opener, loading: URLRequest(url: page(titled: "B")), select: false)

        XCTAssertEqual(browser.tabs.map(\.id), [opener.id, first.id, second.id, otherID])
        XCTAssertEqual(browser.activeTabID, otherID)
        XCTAssertFalse(first.isNewTab)
    }

    func testClosingPlayingTabStopsMediaEvenWhenWebViewIsRetained() async throws {
        let browser = BrowserModel()
        let opener = try XCTUnwrap(browser.activeTab)
        let configuration = browser.makeConfiguration()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let tab = browser.openChildTab(of: opener, configuration: configuration, select: true)
        let webView = try XCTUnwrap(tab.webView)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab.contentView
        window.orderFront(nil)
        defer { window.close() }

        webView.loadHTMLString("<title>Playback test</title>", baseURL: nil)
        try await waitUntil { !tab.isLoading && tab.pageTitle == "Playback test" }

        // A looping PCM WAV keeps WebKit's media session playing without a fixture file.
        _ = try await webView.callAsyncJavaScript("""
            const samples = new Uint8Array(44 + 8000);
            const wav = new DataView(samples.buffer);
            const tag = (offset, text) => samples.set([...text].map(char => char.charCodeAt(0)), offset);
            tag(0, "RIFF");
            wav.setUint32(4, samples.length - 8, true);
            tag(8, "WAVE");
            tag(12, "fmt ");
            wav.setUint32(16, 16, true);
            wav.setUint16(20, 1, true);
            wav.setUint16(22, 1, true);
            wav.setUint32(24, 8000, true);
            wav.setUint32(28, 8000, true);
            wav.setUint16(32, 1, true);
            wav.setUint16(34, 8, true);
            tag(36, "data");
            wav.setUint32(40, samples.length - 44, true);
            samples.fill(128, 44);
            const audio = document.createElement('audio');
            audio.loop = true;
            audio.src = URL.createObjectURL(new Blob([samples], { type: 'audio/wav' }));
            document.body.append(audio);
            audio.play().then(() => { document.title = "Playing"; })
                .catch(error => { document.title = error.name; });
            return true;
            """, contentWorld: .page)
        try await waitUntil { tab.pageTitle != "Playback test" }
        XCTAssertEqual(tab.pageTitle, "Playing")
        let playing = await webView.requestMediaPlaybackState()
        XCTAssertEqual(playing, .playing)

        browser.closeActiveTab()

        XCTAssertNil(tab.webView)
        XCTAssertNil(webView.superview)
        XCTAssertNil(webView.navigationDelegate)
        XCTAssertNil(webView.uiDelegate)
        XCTAssertEqual(browser.activeTabID, opener.id)
        let stopped = await webView.requestMediaPlaybackState()
        XCTAssertEqual(stopped, .suspended)
    }

    func testClosedTabsAreReleased() async throws {
        let browser = BrowserModel()
        weak var closedTab: BrowserTab?
        weak var closedWebView: WKWebView?
        autoreleasepool {
            browser.addTab()
            closedTab = browser.activeTab
            closedWebView = browser.activeTab?.webView
            browser.closeActiveTab()
        }

        XCTAssertNil(closedTab)
        try await waitUntil { closedWebView == nil }
    }
}

@MainActor
func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            XCTFail("Timed out waiting for condition")
            return
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}

import Network
import Observation
import SwiftUI
import WebKit
import XCTest
@testable import Browser

@MainActor
final class BrowserTabTests: XCTestCase {
    private func page(titled title: String) -> URL {
        URL(string: "data:text/html,<title>\(title)</title>")!
    }

    #if ATHAS_NATIVE_PULL_TO_REFRESH
    @available(macOS 27.0, *)
    func testNativePullToRefresh() async throws {
        let browser = BrowserModel()
        let tab = try XCTUnwrap(browser.activeTab)
        let view = try XCTUnwrap(tab.webView)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: PageHost(content: tab.contentView))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.open(page(titled: "Original"))
        try await waitUntil { !tab.isLoading && tab.pageTitle == "Original" }
        try await waitUntil { view.window === window && !view.bounds.isEmpty && !view.isLoading }
        let refresh = try XCTUnwrap(view.refreshController)

        // Deliver the actual wheel phases to WebKit so AppKit chooses the sender.
        func pull(steps: Int) async throws {
            for step in 0...steps {
                let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                               wheel1: step == steps ? 0 : 20, wheel2: 0, wheel3: 0))
                let phase: CGScrollPhase = step == 0 ? .began : step == steps ? .ended : .changed
                cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
                view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg)))
                try await Task.sleep(for: .milliseconds(16))
            }
            try await Task.sleep(for: .milliseconds(650))
        }

        for _ in 0..<2 {
            _ = try await view.evaluateJavaScript("document.title = 'Changed'; 0")
            try await waitUntil { tab.pageTitle == "Changed" }
            try await pull(steps: 1)
            XCTAssertEqual(tab.pageTitle, "Changed")
            try await pull(steps: 45)
            try await waitUntil { !refresh.isRefreshing && !tab.isLoading && tab.pageTitle == "Original" }
        }
    }
    #endif

    func testCompactTabClosuresKeepTheTrailingEdgeInView() async throws {
        let browser = BrowserModel()
        let first = try XCTUnwrap(browser.activeTab)
        for _ in 0..<14 { browser.addTab() }
        browser.selectTab(at: 0)
        let (window, scroll) = try compactTabStripWindow(for: browser)
        defer { window.orderOut(nil) }
        let document = try XCTUnwrap(scroll.documentView)
        func trailingOffset() -> CGFloat {
            document.frame.width - scroll.contentView.bounds.width
        }
        XCTAssertGreaterThan(trailingOffset(), 100)
        scroll.contentView.scroll(to: NSPoint(x: trailingOffset(), y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(150))

        for indexFromEnd in [2, 1] {
            let oldEnd = trailingOffset()
            let closing = browser.tabs[browser.tabs.count - indexFromEnd]
            browser.closeTab(closing.id)
            try await waitUntil { trailingOffset() < oldEnd }
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(scroll.contentView.bounds.minX, trailingOffset(), accuracy: 1)
            XCTAssertEqual(browser.activeTabID, first.id)
        }
    }

    func testClosingTabsToTheLeftKeepsActiveCompactTabAtTheTrailingEdge() async throws {
        let browser = BrowserModel()
        for _ in 0..<14 { browser.addTab() }
        let active = browser.activeTabID
        let (window, scroll) = try compactTabStripWindow(for: browser)
        defer { window.orderOut(nil) }
        let document = try XCTUnwrap(scroll.documentView)
        let previousEnd = document.frame.width - scroll.contentView.bounds.width
        scroll.contentView.scroll(to: NSPoint(x: previousEnd, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(150))

        browser.closeTab(browser.tabs[browser.tabs.count - 3].id)
        try await waitUntil { document.frame.width - scroll.contentView.bounds.width < previousEnd - 100 }
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertEqual(scroll.contentView.bounds.minX,
                       document.frame.width - scroll.contentView.bounds.width, accuracy: 1)
        XCTAssertEqual(browser.activeTabID, active)
    }

    func testClosingCompactTabsInTheMiddlePreservesScrollPosition() async throws {
        let browser = BrowserModel()
        for _ in 0..<14 { browser.addTab() }
        browser.selectTab(at: 5)
        let active = try XCTUnwrap(browser.activeTabID)
        let (window, scroll) = try compactTabStripWindow(for: browser)
        defer { window.orderOut(nil) }

        let offset: CGFloat = 780
        scroll.contentView.scroll(to: NSPoint(x: offset, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(150))

        browser.closeTab(browser.tabs[4].id)
        try await Task.sleep(for: .milliseconds(260))
        XCTAssertEqual(scroll.contentView.bounds.minX, offset, accuracy: 1)
        XCTAssertEqual(browser.activeTabID, active)

        let successor = browser.tabs[5].id
        browser.closeTab(active)
        try await Task.sleep(for: .milliseconds(260))
        XCTAssertEqual(scroll.contentView.bounds.minX, offset, accuracy: 1)
        XCTAssertEqual(browser.activeTabID, successor)
    }

    func testMovingBackgroundCompactTabPreservesScrollPosition() async throws {
        let browser = BrowserModel()
        for _ in 0..<14 { browser.addTab() }
        browser.selectTab(at: 6)
        let active = browser.activeTabID
        let (window, scroll) = try compactTabStripWindow(for: browser)
        defer { window.orderOut(nil) }

        // The selection is docked on the right, then the left. Moving a neighbor
        // across it changes its index even though it wasn't the tab being dragged.
        for (x, from, to) in [(CGFloat(180), 2, 3), (180, 5, 6), (1600, 12, 13), (1600, 6, 5)] {
            scroll.contentView.scroll(to: NSPoint(x: x, y: 0))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(150))
            let moving = browser.tabs[from].id
            XCTAssertNotEqual(moving, active)
            withAnimation(.snappy(duration: 0.18)) {
                browser.moveTab(moving, to: to)
            }
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertEqual(browser.tabs[to].id, moving)
            XCTAssertEqual(browser.activeTabID, active)
            XCTAssertEqual(scroll.contentView.bounds.minX, x, accuracy: 1)
        }
    }

    func testCompactChildTabsAndSelectionKeepTheirEdge() async throws {
        let browser = BrowserModel()
        let opener = try XCTUnwrap(browser.activeTab)
        for _ in 0..<10 { browser.addTab() }
        browser.selectTab(at: 0)
        let (window, scroll) = try compactTabStripWindow(for: browser)
        defer { window.orderOut(nil) }

        var previous: CGFloat = 0
        for index in 1...3 {
            browser.openChildTab(of: opener, select: false)
            if index > 1 {
                try await waitUntil { scroll.contentView.bounds.minX > previous + 1 }
            }
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(browser.activeTabID, opener.id)
            previous = scroll.contentView.bounds.minX
        }
        // Selecting the rightmost visible child expands it toward the left.
        browser.selectTab(at: 3)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(scroll.contentView.bounds.minX, previous, accuracy: 1)
        browser.selectTab(at: 0)
        try await waitUntil { abs(scroll.contentView.bounds.minX) < 1 }
    }

    func testNewCompactTabScrollPassesThroughIntermediateOffsets() async throws {
        let browser = BrowserModel()
        for _ in 0..<10 { browser.addTab() }
        let (window, scroll) = try compactTabStripWindow(for: browser)
        defer { window.orderOut(nil) }
        let document = try XCTUnwrap(scroll.documentView)
        let initial = document.frame.width - scroll.contentView.bounds.width
        scroll.contentView.scroll(to: NSPoint(x: initial, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(150))

        browser.addTab()
        var offsets: [CGFloat] = []
        for _ in 0..<45 {
            offsets.append(scroll.contentView.bounds.minX)
            try await Task.sleep(for: .milliseconds(8))
        }
        let end = document.frame.width - scroll.contentView.bounds.width
        XCTAssertGreaterThan(end, initial + 100)
        XCTAssertEqual(scroll.contentView.bounds.minX, end, accuracy: 1)
        XCTAssertTrue(offsets.contains { $0 > initial + 2 && $0 < end - 2 },
                      "Expected intermediate scroll offsets after adding a tab")
    }

    func testMovingActiveCompactTabOnlyScrollsWhenClipped() async throws {
        let browser = BrowserModel()
        let active = try XCTUnwrap(browser.activeTabID)
        for _ in 0..<14 { browser.addTab() }
        browser.selectTab(at: 0)
        let (window, scroll) = try compactTabStripWindow(for: browser)
        defer { window.orderOut(nil) }
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertEqual(scroll.contentView.bounds.minX, 0, accuracy: 1)

        browser.moveTab(active, to: 1)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(scroll.contentView.bounds.minX, 0, accuracy: 1)

        browser.moveTab(active, to: browser.tabs.count - 1)
        let trailingOffset = document.frame.width - scroll.contentView.bounds.width
        try await waitUntil { abs(scroll.contentView.bounds.minX - trailingOffset) < 1 }
        browser.moveTab(active, to: 0)
        try await waitUntil { abs(scroll.contentView.bounds.minX) < 1 }
        XCTAssertEqual(browser.activeTabID, active)
    }

    private func compactTabStripWindow(for browser: BrowserModel) throws -> (NSWindow, NSScrollView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 50),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let hosting = NSHostingView(rootView: TabStrip(browser: browser, layout: .compact,
                                                        isFullScreen: false, hoverCardTabID: .constant(nil)))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)

        func horizontalScrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap(horizontalScrollView).first
        }
        hosting.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(horizontalScrollView(in: hosting))
        return (window, scroll)
    }

    func testRepeatedVideoFullscreen() async throws {
        let browser = BrowserModel()
        let tab = try XCTUnwrap(browser.activeTab)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = tab.contentView
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.open(page(titled: "Video"))
        try await waitUntil { tab.pageTitle == "Video" && !tab.isLoading }
        let view = try XCTUnwrap(tab.webView)
        let container = try XCTUnwrap(view.superview)
        _ = try await view.callAsyncJavaScript("""
            const canvas = document.createElement('canvas');
            const context = canvas.getContext('2d');
            const video = document.createElement('video');
            video.muted = true;
            video.playsInline = true;
            document.body.append(video);
            video.srcObject = canvas.captureStream(30);
            window.testVideo = video;
            const paint = () => {
                context.fillStyle = 'rgb(30, 180, 100)';
                context.fillRect(0, 0, canvas.width, canvas.height);
            };
            setInterval(paint, 32);
            await video.play();
            """, contentWorld: .page)

        let inspector = try XCTUnwrap(view.value(forKey: "_inspector") as? NSObject)
        defer { inspector.perform(NSSelectorFromString("close")) }
        for pass in 1...5 {
            if pass == 3 {
                WebInspector.show(for: view)
                try await waitUntil { inspector.value(forKey: "isVisible") as? Bool == true }
                inspector.perform(NSSelectorFromString("attach"))
                try await waitUntil { WebInspector.dockedView(for: view) != nil }
            }
            _ = try await view.callAsyncJavaScript("await window.testVideo.requestFullscreen();", contentWorld: .page)
            try await waitUntil { view.fullscreenState == .inFullscreen }
            XCTAssertNotNil(view.window)
            XCTAssertFalse(view.window === window)
            let videoIsRendering = try await view.callAsyncJavaScript("""
                const video = window.testVideo;
                const presented = await Promise.race([
                    new Promise(resolve => video.requestVideoFrameCallback(() => resolve(true))),
                    new Promise(resolve => setTimeout(() => resolve(false), 2000))
                ]);
                return presented && document.fullscreenElement === video;
                """, contentWorld: .page) as? Bool
            XCTAssertEqual(videoIsRendering, true, "Fullscreen cycle \(pass)")
            XCTAssertTrue(browser.exitActivePageFullscreen())
            try await waitUntil { view.fullscreenState == .notInFullscreen && view.superview === container }
            XCTAssertTrue(view.window === window, "Cycle \(pass): state \(view.fullscreenState.rawValue), view \(String(describing: view.superview)), original container window \(String(describing: container.window))")
            if pass >= 3 {
                try await waitUntil {
                    guard let dock = WebInspector.dockedView(for: view) else { return false }
                    return view.frame.minY == dock.frame.maxY && view.frame.maxY == container.bounds.maxY
                }
            }
        }
    }

    func testFindShortcutFollowsInspectorFocus() async throws {
        let browser = BrowserModel()
        let tab = try XCTUnwrap(browser.activeTab)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = tab.contentView
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.open(page(titled: "Find"))
        try await waitUntil { !tab.isLoading && tab.pageTitle == "Find" }
        let web = try XCTUnwrap(tab.webView)
        let inspector = try XCTUnwrap(web.value(forKey: "_inspector") as? NSObject)
        defer { inspector.perform(NSSelectorFromString("close")) }
        WebInspector.show(for: web)
        try await waitUntil { inspector.value(forKey: "isVisible") as? Bool == true }
        inspector.perform(NSSelectorFromString("attach"))
        try await waitUntil { WebInspector.dockedView(for: web) != nil }
        let frontend = try XCTUnwrap(WebInspector.dockedView(for: web) as? WKWebView)
        let container = try XCTUnwrap(web.superview as? NSTextFinderBarContainer)
        _ = try await frontend.evaluateJavaScript("""
            WI.showElementsTab();
            WI.showMainFrameDOMTree();
            void 0;
            """)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                  timestamp: 1, windowNumber: window.windowNumber, context: nil,
                                                  characters: "f", charactersIgnoringModifiers: "f",
                                                  isARepeat: false, keyCode: 3))
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(frontend))
        XCTAssertTrue(BrowserWindow.handleFindShortcut(event, tab: tab, in: window))
        var inspectorFindVisible = false
        for _ in 0..<30 {
            inspectorFindVisible = try await frontend.evaluateJavaScript(
                "Boolean(document.querySelector('.find-banner.showing'))"
            ) as? Bool == true
            if inspectorFindVisible { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(inspectorFindVisible)
        XCTAssertFalse(container.isFindBarVisible)

        XCTAssertTrue(window.makeFirstResponder(web))
        XCTAssertTrue(BrowserWindow.handleFindShortcut(event, tab: tab, in: window))
        try await waitUntil { container.isFindBarVisible }
        tab.performFind(.hideFindInterface)
        try await waitUntil { !container.isFindBarVisible }
    }

    func testDockedInspectorSurvivesReload() async throws {
        let browser = BrowserModel()
        let tab = try XCTUnwrap(browser.activeTab)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = tab.contentView
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.open(page(titled: "Inspector"))
        try await waitUntil { !tab.isLoading && tab.pageTitle == "Inspector" }
        let view = try XCTUnwrap(tab.webView)
        let inspector = try XCTUnwrap(view.value(forKey: "_inspector") as? NSObject)
        defer { inspector.perform(NSSelectorFromString("close")) }
        WebInspector.show(for: view)
        try await waitUntil { inspector.value(forKey: "isVisible") as? Bool == true }
        inspector.perform(NSSelectorFromString("attach"))
        try await waitUntil { WebInspector.dockedView(for: view) != nil && view.frame.height < 800 }
        _ = try await view.evaluateJavaScript("document.title = 'Changed'")
        try await waitUntil { tab.pageTitle == "Changed" }
        tab.reloadPage()
        try await waitUntil { !tab.isLoading && tab.pageTitle == "Inspector" }
        XCTAssertTrue(WebInspector.isOpen(for: view))
        let frontend = try XCTUnwrap(inspector.value(forKey: "inspectorWebView") as? NSView)
        XCTAssertEqual(view.frame.minY, frontend.frame.maxY)
        let adapter = try XCTUnwrap(view.superview)
        let height = try XCTUnwrap(adapter.constraints.first {
            $0.firstItem === view && $0.secondItem === adapter && $0.firstAttribute == .height
        })
        // Reproduce an adapter update replacing its page height while docked.
        // The next layout must restore the dock inset even though its size did not change.
        let originalDockedConstant = height.constant
        height.constant += frontend.frame.height
        tab.contentView.layoutSubtreeIfNeeded()
        try await waitUntil { height.constant == originalDockedConstant && view.frame.minY == frontend.frame.maxY }

        // The page's native finder can also change the adapter's constraints.
        let finder = try XCTUnwrap(adapter as? NSTextFinderBarContainer)
        tab.performFind(.showFindInterface)
        try await waitUntil { finder.isFindBarVisible && view.frame.minY == frontend.frame.maxY }
        tab.performFind(.hideFindInterface)
        // Visibility changes before the find bar finishes animating out.
        try await waitUntil {
            !finder.isFindBarVisible && view.frame.minY == frontend.frame.maxY &&
                view.frame.maxY == adapter.bounds.maxY
        }
        let dockedSize = view.frame.size
        XCTAssertLessThan(dockedSize.height, 800)
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(frontend.window?.isVisible == true)
            XCTAssertTrue(frontend.window === window)
            XCTAssertEqual(view.frame.size, dockedSize)
        }
        let inspectorWebView = try XCTUnwrap(frontend as? WKWebView)
        _ = try await inspectorWebView.evaluateJavaScript("WI._dockRight(); void 0;")
        try await waitUntil {
            frontend.autoresizingMask.contains(.minXMargin) && view.frame.maxX == frontend.frame.minX
        }
        _ = try await inspectorWebView.evaluateJavaScript("WI._dockLeft(); void 0;")
        try await waitUntil {
            frontend.autoresizingMask.contains(.maxXMargin) && view.frame.minX == frontend.frame.maxX
        }
        _ = try await inspectorWebView.evaluateJavaScript("WI._dockBottom(); void 0;")
        try await waitUntil {
            frontend.autoresizingMask.contains(.width) && view.frame.minY == frontend.frame.maxY
        }
        window.setContentSize(NSSize(width: 1100, height: 900))
        try await waitUntil {
            view.frame.width == 1100 && view.frame.maxY == 900 && view.frame.minY == frontend.frame.maxY
        }
        inspector.perform(NSSelectorFromString("close"))
        try await waitUntil { view.frame.size == NSSize(width: 1100, height: 900) }
        window.setContentSize(NSSize(width: 1000, height: 800))
        try await waitUntil { view.frame == NSRect(x: 0, y: 0, width: 1000, height: 800) }
    }

    func testNativeFindNavigator() async throws {
        let browser = BrowserModel()
        let tab = try XCTUnwrap(browser.activeTab)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = tab.contentView
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.open(page(titled: "Search"))
        try await waitUntil { !tab.isLoading && tab.pageTitle == "Search" }
        let view = try XCTUnwrap(tab.webView)
        XCTAssertFalse(view.superview === tab.contentView)
        browser.showFindBar()
        try await waitUntil { view.frame.height > 0 && view.frame.height < 400 }
        XCTAssertTrue(view.navigationDelegate is PageDelegate)
        let bar = try XCTUnwrap((view.superview as? NSTextFinderBarContainer)?.findBarView)
        try await waitUntil { bar.frame.width == 960 && bar.frame.minX == 220 }
        window.setContentSize(NSSize(width: 700, height: 400))
        try await waitUntil { bar.frame.width == 700 && bar.frame.minX == 0 }
        tab.performFind(.hideFindInterface)
        try await waitUntil { view.frame.height == 400 }

        browser.showFindBar()
        try await waitUntil { view.frame.height > 0 && view.frame.height < 400 }
        browser.closeTab(tab.id)
        XCTAssertNil(tab.webView)
        XCTAssertTrue(tab.contentView.subviews.isEmpty)
    }

    func testTabMirrorsWebViewStateAndHistory() async throws {
        let browser = BrowserModel()
        let tab = try XCTUnwrap(browser.activeTab)

        let progressChanged = expectation(description: "Page progress is observable")
        withObservationTracking {
            XCTAssertEqual(tab.estimatedProgress, 0)
        } onChange: {
            progressChanged.fulfill()
        }
        browser.open(page(titled: "First"))
        try await waitUntil { !tab.isLoading && tab.pageTitle == "First" }
        await fulfillment(of: [progressChanged], timeout: 2)
        XCTAssertEqual(tab.estimatedProgress, 1)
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

        browser.goForward()
        try await waitUntil { tab.pageTitle == "Second" && tab.canGoBack }
        XCTAssertTrue(tab.forwardList.isEmpty)
    }

    func testReloadUsesTheCurrentTabUserAgent() async throws {
        let browser = BrowserModel()
        let tab = try XCTUnwrap(browser.activeTab)
        let view = try XCTUnwrap(tab.webView)
        XCTAssertFalse(view.superview === tab.contentView)
        browser.open(page(titled: "Reload test"))
        try await waitUntil { !tab.isLoading && tab.pageTitle == "Reload test" }

        _ = try await view.evaluateJavaScript("document.title = 'Changed'; 0")
        try await waitUntil { tab.pageTitle == "Changed" }
        browser.reload()
        try await waitUntil { !tab.isLoading && tab.pageTitle == "Reload test" }

        tab.customUserAgent = "AthasTest/1.0"
        let userAgent = try await view.evaluateJavaScript("navigator.userAgent") as? String
        XCTAssertEqual(userAgent, "AthasTest/1.0")
    }

    func testStopLoadingCancelsPendingPageRequest() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let requestArrived = expectation(description: "WebKit started the HTTP request")
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                guard data?.isEmpty == false else { return }
                requestArrived.fulfill()
                // Keep the socket open and wait for WebKit to stop the request.
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                    connection.cancel()
                }
            }
        }
        listener.start(queue: .main)
        defer { listener.cancel() }
        try await waitUntil { (listener.port?.rawValue ?? 0) != 0 }
        let port = try XCTUnwrap(listener.port)
        let browser = BrowserModel()
        let tab = try XCTUnwrap(browser.activeTab)
        browser.open(try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/")))
        await fulfillment(of: [requestArrived], timeout: 5)
        XCTAssertTrue(tab.isLoading)
        browser.stopLoading()
        try await waitUntil { !tab.isLoading }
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

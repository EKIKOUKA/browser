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

    func testInspectorPayloadShowsCapturedRequests() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        @Sendable func readRequest(_ connection: NWConnection, _ buffer: Data = Data()) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                guard error == nil, let data else { connection.cancel(); return }
                let request = buffer + data
                guard let separator = request.range(of: Data("\r\n\r\n".utf8)) else {
                    if complete { connection.cancel() } else { readRequest(connection, request) }
                    return
                }
                let headers = String(decoding: request[..<separator.lowerBound], as: UTF8.self)
                let length = headers.components(separatedBy: "\r\n").first {
                    $0.lowercased().hasPrefix("content-length:")
                }.flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                guard request.count - separator.upperBound >= length else {
                    if complete { connection.cancel() } else { readRequest(connection, request) }
                    return
                }
                let isJSON = headers.hasPrefix("POST /json ")
                let numbers = (0..<70).map { String($0) }.joined(separator: ",")
                let body = isJSON ? ")]}'\n{\"received\":{\"count\":7},\"items\":[\(numbers)]}" : "<title>Payload fixture</title>"
                let contentType = isJSON ? "application/json" : "text/html"
                let response = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                connection.send(content: Data(response.utf8), isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            readRequest(connection)
        }
        listener.start(queue: .main)
        defer { listener.cancel() }
        try await waitUntil { (listener.port?.rawValue ?? 0) != 0 }
        let port = try XCTUnwrap(listener.port)
        let browser = BrowserModel()
        let tab = try XCTUnwrap(browser.activeTab)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = tab.contentView
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        browser.open(try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/")))
        try await waitUntil { !tab.isLoading && tab.pageTitle == "Payload fixture" }
        let web = try XCTUnwrap(tab.webView)
        let inspector = try XCTUnwrap(web.value(forKey: "_inspector") as? NSObject)
        defer { inspector.perform(NSSelectorFromString("close")) }
        WebInspector.show(for: web)
        try await waitUntil { inspector.value(forKey: "isVisible") as? Bool == true }
        inspector.perform(NSSelectorFromString("attach"))
        try await waitUntil { WebInspector.dockedView(for: web) != nil }
        let frontend = try XCTUnwrap(WebInspector.dockedView(for: web) as? WKWebView)
        let stylingApplied = try await frontend.callAsyncJavaScript("""
            for (let pass = 0; pass < 60; ++pass) {
                if (document.getElementById("athas-inspector-style")) {
                    WI.showNetworkTab();
                    return getComputedStyle(document.querySelector(".tab-bar > .tabs > .item")).borderRadius === "12px";
                }
                await new Promise(resolve => setTimeout(resolve, 50));
            }
            return false;
            """, contentWorld: .page) as? Bool
        XCTAssertEqual(stylingApplied, true)

        _ = try await web.callAsyncJavaScript(#"""
            const requests = [
                () => fetch("/query?tag=one&tag=two&city=New+York"),
                () => fetch("/form", {method: "POST", body: new URLSearchParams([["person", "Alex Smith"], ["person", "Morgan"]])}),
                () => fetch("/json", {method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify({nested: {enabled: true}, items: Array.from({length: 70}, (_, index) => index)})}),
            ];
            const multipart = new FormData();
            multipart.append("message", "multipart example");
            requests.push(() => fetch("/multipart", {method: "POST", body: multipart}));
            for (const send of requests) {
                const response = await Promise.race([
                    send().then(response => response.text()),
                    new Promise((_, reject) => setTimeout(() => reject(new Error("Fixture request timed out")), 3000)),
                ]);
                if (!response) throw new Error("Empty fixture response");
            }
            """#, contentWorld: .page)

        for (path, expected) in [
            ("/query?", ["tag", "one", "two", "New York"]),
            ("/form", ["person", "Alex Smith", "Morgan"]),
            ("/multipart", ["message", "multipart example"]),
            ("/json", ["nested", "enabled: true"]),
        ] {
            let payload = try await frontend.callAsyncJavaScript("""
                const tab = WI.tabBrowser.selectedTabContentView;
                const table = tab._networkTableContentView;
                let entry;
                for (let pass = 0; pass < 50; ++pass) {
                    entry = table._activeCollection.entries.find(entry => entry.resource?.url.includes(path));
                    if (entry) break;
                    await new Promise(resolve => setTimeout(resolve, 20));
                }
                if (!entry) return "No matching network entry";
                tab.showRepresentedObject(entry.resource);
                const detail = table._detailView;
                const item = detail?.detailNavigationItemForIdentifier("athas-payload");
                if (!item) return "Missing Payload navigation item";
                detail._contentBrowser.navigationBar.selectedNavigationItem = item;
                for (let pass = 0; pass < 50; ++pass) {
                    const payload = document.querySelector(".athas-request-payload");
                    if (payload?.innerText) {
                        if (path !== "/json") return payload.innerText;
                        const nested = payload.querySelector(".athas-json-children details");
                        if (nested) {
                            nested.open = true;
                            if (nested.querySelector(".athas-json-children"))
                                return payload.innerText;
                        }
                    }
                    await new Promise(resolve => setTimeout(resolve, 20));
                }
                return "Payload view unavailable";
                """, arguments: ["path": path], contentWorld: .page) as? String ?? ""
            for value in expected {
                XCTAssertTrue(payload.contains(value), "\(path) expected \(value) in \(payload)")
            }
        }

        let preview = try await frontend.callAsyncJavaScript("""
            const detail = WI.tabBrowser.selectedTabContentView._networkTableContentView._detailView;
            const browser = detail._contentBrowser;
            browser.navigationBar.selectedNavigationItem = detail.detailNavigationItemForIdentifier("preview");
            const button = detail.element.querySelector(".athas-parse-response");
            if (!button) return "Missing View Parsed";
            button.click();
            for (let pass = 0; pass < 50; ++pass) {
                const panel = detail.element.querySelector(".athas-response-preview");
                const group = panel?.querySelector(".athas-json-children details");
                if (group) {
                    group.open = true;
                    if (group.querySelector(".athas-json-children"))
                        return panel.innerText;
                }
                await new Promise(resolve => setTimeout(resolve, 20));
            }
            return "Parsed response unavailable: " + detail.element.innerText.slice(0, 600);
            """, contentWorld: .page) as? String ?? ""
        XCTAssertTrue(preview.contains("received"), preview)
        XCTAssertTrue(preview.contains("count: 7"), preview)
        XCTAssertFalse(preview.contains("enabled: true"), "Preview should show the response")

        let scrollAndCopy = """
            const panel = document.querySelector(selector);
            const scrollArea = panel.querySelector(".athas-inspector-scroll");
            const rows = () => Array.from(scrollArea.querySelectorAll(".athas-json-row"));
            const find = (text) => rows().find(row => row.textContent === text);
            const array = find("items: [0, 1, 2, 3, 4, …]");
            array.parentElement.open = true;
            find('nested: {"enabled": true}')?.parentElement.setAttribute("open", "");
            for (let pass = 0; pass < 30 && (!find("69: 69") || !find(scalarName)); ++pass)
                await new Promise(resolve => setTimeout(resolve, 20));
            scrollArea.scrollTo(0, scrollArea.scrollHeight);
            const finalRow = find("69: 69");
            const visible = finalRow && finalRow.getBoundingClientRect().bottom <= scrollArea.getBoundingClientRect().bottom + 1;
            const top = scrollArea.scrollTop;
            scrollArea.scrollTo(0, 0);
            array.parentElement.open = false;

            // Test the real menu registrations without opening a modal menu or replacing the user's clipboard.
            const originalMenu = WI.ContextMenu.createFromEvent;
            const host = InspectorFrontendHost;
            const originalCopy = host.copyText;
            const copied = [];
            const items = [];
            try {
                WI.ContextMenu.createFromEvent = (event) => {
                    event.stopPropagation();
                    event.preventDefault();
                    return {appendItem(label, action) { items.push({label, action}); }};
                };
                host.copyText = (text) => copied.push(text);
                if (host.copyText === originalCopy) throw new Error("Copy handler could not be intercepted");
                const object = find(objectName);
                object.dispatchEvent(new MouseEvent("contextmenu", {bubbles: true, cancelable: true, button: 2}));
                for (const {action} of items.splice(0))
                    action();
                const scalar = find(scalarName);
                scalar.dispatchEvent(new MouseEvent("contextmenu", {bubbles: true, cancelable: true, button: 2}));
                for (const {action} of items)
                    action();
            } finally {
                WI.ContextMenu.createFromEvent = originalMenu;
                host.copyText = originalCopy;
            }
            const root = rows()[0];
            const scalar = find(scalarName);
            const rootBounds = root.getBoundingClientRect();
            const scalarBounds = scalar.getBoundingClientRect();
            return {top, visible, copied,
                    inset: getComputedStyle(root).paddingInlineStart,
                    nestedInset: getComputedStyle(scalar).paddingInlineStart,
                    fullWidth: scalarBounds.left === rootBounds.left &&
                        scalarBounds.right === rootBounds.right &&
                        Math.abs(rootBounds.width - scrollArea.clientWidth) <= 1,
                    overflow: getComputedStyle(array).textOverflow};
            """

        let response = try await frontend.callAsyncJavaScript(scrollAndCopy, arguments: [
            "selector": ".athas-response-preview",
            "objectName": #"received: {"count": 7}"#, "scalarName": "count: 7",
        ], contentWorld: .page) as? [String: Any] ?? [:]
        XCTAssertGreaterThan(response["top"] as? Double ?? 0, 0)
        XCTAssertEqual(response["visible"] as? Bool, true)
        XCTAssertEqual(response["copied"] as? [String], ["{\"count\":7}", "$.received", "{\n  \"count\": 7\n}", "7", "$.received.count"])
        XCTAssertEqual(response["inset"] as? String, "26px")
        XCTAssertEqual(response["nestedInset"] as? String, "58px")
        XCTAssertEqual(response["fullWidth"] as? Bool, true)
        XCTAssertEqual(response["overflow"] as? String, "ellipsis")
        if let image = try? await frontend.takeSnapshot(configuration: nil) {
            let attachment = XCTAttachment(image: image)
            attachment.name = "Inspector response summaries"
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        _ = try await frontend.callAsyncJavaScript("""
            const detail = WI.tabBrowser.selectedTabContentView._networkTableContentView._detailView;
            detail._contentBrowser.navigationBar.selectedNavigationItem = detail.detailNavigationItemForIdentifier("athas-payload");
            """, contentWorld: .page)
        let request = try await frontend.callAsyncJavaScript(scrollAndCopy, arguments: [
            "selector": ".athas-request-payload",
            "objectName": "items: [0, 1, 2, 3, 4, …]", "scalarName": "enabled: true",
        ], contentWorld: .page) as? [String: Any] ?? [:]
        XCTAssertGreaterThan(request["top"] as? Double ?? 0, 0)
        XCTAssertEqual(request["visible"] as? Bool, true)
        XCTAssertEqual((request["copied"] as? [String])?.last, "$.nested.enabled")
        XCTAssertEqual((request["copied"] as? [String])?.dropLast().last, "true")
        XCTAssertEqual((request["copied"] as? [String])?.dropFirst().first, "$.items")

        // Reopen Preview so the existing test can still verify restoring its original source.
        _ = try await frontend.callAsyncJavaScript("""
            const detail = WI.tabBrowser.selectedTabContentView._networkTableContentView._detailView;
            detail._contentBrowser.navigationBar.selectedNavigationItem = detail.detailNavigationItemForIdentifier("preview");
            detail.element.querySelector(".athas-parse-response").click();
            """, contentWorld: .page)

        let toggles = try await frontend.callAsyncJavaScript("""
            const tab = WI.tabBrowser.selectedTabContentView;
            const table = tab._networkTableContentView;
            const detail = table._detailView;
            const preview = detail.element.querySelector(".athas-response-preview");
            const inlineButton = preview.querySelector("summary button");
            const inline = Boolean(inlineButton && getComputedStyle(detail.element.querySelector(".athas-parse-response")).display === "none");
            inlineButton.click();
            const source = preview.querySelector("pre").textContent;
            inlineButton.click();
            const restored = Boolean(preview.querySelector(".athas-json-tree"));
            const entry = table._activeCollection.entries.find(entry => entry.resource?.url.includes("/query?"));
            tab.showRepresentedObject(entry.resource);
            table._detailView._contentBrowser.navigationBar.selectedNavigationItem =
                table._detailView.detailNavigationItemForIdentifier("athas-payload");
            const payload = document.querySelector(".athas-request-payload");
            const [sourceButton, encodedButton] = payload.querySelectorAll("button");
            const initial = payload.querySelector("table").innerText;
            sourceButton.click();
            const raw = payload.querySelector("pre").innerText;
            sourceButton.click();
            encodedButton.click();
            const encoded = payload.querySelector("table").innerText;
            encodedButton.click();
            return {inline, restored, source, initial, raw, encoded, decoded: payload.querySelector("table").innerText};
            """, contentWorld: .page) as? [String: Any] ?? [:]
        XCTAssertEqual(toggles["inline"] as? Bool, true)
        XCTAssertEqual(toggles["restored"] as? Bool, true)
        XCTAssertTrue((toggles["source"] as? String)?.hasPrefix(")]}'\n") == true)
        XCTAssertTrue((toggles["source"] as? String)?.contains(#""received":{"count":7}"#) == true)
        XCTAssertTrue((toggles["initial"] as? String)?.contains("New York") == true)
        XCTAssertEqual(toggles["raw"] as? String, "tag=one&tag=two&city=New+York")
        XCTAssertTrue((toggles["encoded"] as? String)?.contains("New+York") == true)
        XCTAssertEqual(toggles["initial"] as? String, toggles["decoded"] as? String)
        let original = try await frontend.evaluateJavaScript("WI.settings.frontendAppearance.value") as? String ?? "system"
        var tints: [String] = []
        for appearance in ["light", "dark"] {
            let style = try await frontend.callAsyncJavaScript("""
                WI.settings.frontendAppearance.value = appearance;
                await new Promise(resolve => setTimeout(resolve, 100));
                const bar = document.querySelector(".tab-bar");
                const selected = bar.querySelector(".item.selected");
                const selection = getComputedStyle(selected, "::before");
                const icon = getComputedStyle(selected.querySelector(".icon"));
                const item = getComputedStyle(selected);
                const lastControl = Array.from(bar.querySelectorAll(".tabs > .item.pinned:not(.hidden)")).at(-1);
                const trailingGap = bar.getBoundingClientRect().right - lastControl.getBoundingClientRect().right;
                const height = bar.getBoundingClientRect().height;
                const override = document.body.style.getPropertyValue("--tab-bar-height");
                document.body.style.removeProperty("--tab-bar-height");
                const stockHeight = bar.getBoundingClientRect().height;
                document.body.style.setProperty("--tab-bar-height", override);
                return {heightIncrease: String(height - stockHeight), trailingGap: String(trailingGap), filter: getComputedStyle(bar).backdropFilter, tint: selection.backgroundColor,
                        radius: selection.borderRadius, top: selection.top, left: selection.left,
                        icon: icon.width, padding: item.paddingInlineStart, grows: item.flexGrow};
                """, arguments: ["appearance": appearance], contentWorld: .page) as? [String: String] ?? [:]
            XCTAssertTrue(style["filter"]?.contains("blur") == true)
            XCTAssertEqual(style["radius"], "10px")
            XCTAssertEqual(Double(style["heightIncrease"] ?? "") ?? 0, 4, accuracy: 0.5)
            XCTAssertEqual(style["top"], "3px")
            XCTAssertEqual(style["left"], "1px")
            XCTAssertEqual(style["icon"], "14px")
            XCTAssertEqual(style["padding"], "6px")
            XCTAssertEqual(style["grows"], "0")
            XCTAssertEqual(Double(style["trailingGap"] ?? "") ?? -100, 0, accuracy: 2)
            if appearance == "light" {
                XCTAssertEqual(style["tint"], "rgb(220, 230, 241)")
            }
            tints.append(style["tint"] ?? "")
            if let image = try? await frontend.takeSnapshot(configuration: nil) {
                let attachment = XCTAttachment(image: image)
                attachment.name = "Inspector glass \(appearance)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
        _ = try await frontend.callAsyncJavaScript("WI.settings.frontendAppearance.value = original;",
                                                   arguments: ["original": original], contentWorld: .page)
        XCTAssertEqual(Set(tints).count, 2, "\(tints)")

        window.setContentSize(NSSize(width: 760, height: 800))
        try await waitUntil { frontend.frame.width == 760 }
        let compactTabs = try await frontend.callAsyncJavaScript("""
            await new Promise(resolve => setTimeout(resolve, 100));
            const bar = document.querySelector(".tab-bar");
            const selected = bar.querySelector(".item.selected");
            const rect = selected.getBoundingClientRect();
            return rect.width > 0 && rect.right <= bar.getBoundingClientRect().right;
            """, contentWorld: .page) as? Bool
        XCTAssertEqual(compactTabs, true)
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

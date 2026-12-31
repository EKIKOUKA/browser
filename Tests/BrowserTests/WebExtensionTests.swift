import Network
import WebKit
import XCTest
@testable import Browser

final class ChromeWebStoreTests: XCTestCase {
    private let uBlockLite = "ddkjiahejlhfcafbddmgiahcphecmpfh"

    func testReadsTheExtensionIDFromStorePages() {
        XCTAssertEqual(ChromeWebStore.extensionID(from: URL(string:
            "https://chromewebstore.google.com/detail/ublock-origin-lite/\(uBlockLite)")), uBlockLite)
        XCTAssertEqual(ChromeWebStore.extensionID(from: URL(string:
            "https://chromewebstore.google.com/detail/\(uBlockLite)?hl=tr")), uBlockLite)
        XCTAssertEqual(ChromeWebStore.extensionID(from: URL(string:
            "https://chrome.google.com/webstore/detail/name/\(uBlockLite)")), uBlockLite)
    }

    func testIgnoresOtherPages() {
        XCTAssertNil(ChromeWebStore.extensionID(from: URL(string: "https://chromewebstore.google.com/category/extensions")))
        XCTAssertNil(ChromeWebStore.extensionID(from: URL(string: "https://example.com/detail/\(uBlockLite)")))
        XCTAssertNil(ChromeWebStore.extensionID(from: URL(string: "https://chromewebstore.google.com/detail/short")))
        XCTAssertFalse(ChromeWebStore.isExtensionID(String(repeating: "z", count: 32)))
    }

    func testUnwrapsPackages() throws {
        let zip = Data([0x50, 0x4B, 0x03, 0x04, 1, 2, 3])
        var crx3 = Data("Cr24".utf8)
        crx3 += Data([3, 0, 0, 0, 4, 0, 0, 0, 9, 9, 9, 9]) + zip
        var crx2 = Data("Cr24".utf8)
        crx2 += Data([2, 0, 0, 0, 2, 0, 0, 0, 1, 0, 0, 0, 7, 7, 8]) + zip

        XCTAssertEqual(try ChromeWebStore.archive(fromPackage: crx3), zip)
        XCTAssertEqual(try ChromeWebStore.archive(fromPackage: crx2), zip)
        XCTAssertEqual(try ChromeWebStore.archive(fromPackage: zip), zip)
    }

    func testRejectsBrokenPackages() {
        XCTAssertThrowsError(try ChromeWebStore.archive(fromPackage: Data("not a package".utf8)))
        var truncated = Data("Cr24".utf8)
        truncated += Data([3, 0, 0, 0, 200, 0, 0, 0])
        XCTAssertThrowsError(try ChromeWebStore.archive(fromPackage: truncated))
        var unknown = Data("Cr24".utf8)
        unknown += Data([9, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertThrowsError(try ChromeWebStore.archive(fromPackage: unknown)) { error in
            XCTAssertEqual(error as? ChromeWebStore.PackageError, .unsupportedVersion(9))
        }
    }

    func testAsksTheStoreForAPackageByID() {
        let url = ChromeWebStore.packageURL(for: uBlockLite).absoluteString
        XCTAssertTrue(url.hasPrefix("https://clients2.google.com/service/update2/crx?"))
        XCTAssertTrue(url.contains("x=id%3D\(uBlockLite)%26uc"))
    }
}

@MainActor
final class WebExtensionStoreTests: XCTestCase {
    func testComparesVersionsNumerically() {
        XCTAssertTrue(WebExtensionStore.isVersion("1.10.0", newerThan: "1.9.3"))
        XCTAssertTrue(WebExtensionStore.isVersion("2026.1021.1354", newerThan: "2026.1007.2010"))
        XCTAssertFalse(WebExtensionStore.isVersion("1.2", newerThan: "1.2"))
        XCTAssertFalse(WebExtensionStore.isVersion("1.2", newerThan: "1.10"))
        XCTAssertTrue(WebExtensionStore.isVersion("1.0", newerThan: nil))
    }

    func testDescribesWhatAnExtensionCanDo() throws {
        let all = try WKWebExtension.MatchPattern(string: "<all_urls>")
        XCTAssertEqual(WebExtensionPrompts.describe([.tabs, .storage], patterns: [all]),
                       ["Read and change all your data on all websites", "Read your browsing history"])
        let site = try WKWebExtension.MatchPattern(string: "*://*.example.com/*")
        XCTAssertEqual(WebExtensionPrompts.describe([.storage], patterns: [site]),
                       ["Read and change your data on example.com"])
        XCTAssertEqual(WebExtensionPrompts.describe([.storage, .alarms], patterns: []), [])
    }

    func testWithoutAFolderNothingCanBeInstalledOrIsKept() {
        let store = WebExtensionStore(defaults: nil, folder: nil, persistentID: nil, dataStore: .nonPersistent())
        XCTAssertFalse(store.canInstall)
        XCTAssertTrue(store.installed.isEmpty)
        XCTAssertFalse(store.controller.configuration.isPersistent)
    }

    func testPrivateWindowsRunNoExtensions() {
        let store = WebExtensionStore(defaults: nil, folder: nil, persistentID: nil, dataStore: .nonPersistent())
        let browser = BrowserModel(websiteDataStore: .nonPersistent(), extensions: store)
        XCTAssertNil(browser.extensions)
        XCTAssertNil(browser.makeConfiguration().webExtensionController)
    }

    func testNormalWindowsRunTheProfilesExtensions() {
        let store = WebExtensionStore(defaults: nil, folder: nil, persistentID: nil, dataStore: .default())
        let browser = BrowserModel(websiteDataStore: .default(), extensions: store)
        XCTAssertTrue(browser.makeConfiguration().webExtensionController === store.controller)
        XCTAssertTrue(browser.tabs.first?.extensionTab.tab === browser.tabs.first)
        XCTAssertTrue(browser.extensionWindow.browser === browser)
    }
}

@MainActor
final class SiteCompatibilityTests: XCTestCase {
    func testSitesShareTheirChoiceAcrossSubdomains() {
        let compatibility = SiteCompatibility()
        compatibility.setIdentity(.chrome, for: URL(string: "https://www.example.com/page"))

        XCTAssertEqual(compatibility.identity(for: URL(string: "https://app.example.com/")), .chrome)
        XCTAssertEqual(compatibility.identity(for: URL(string: "https://other.org/")), .safari)
        XCTAssertNotNil(compatibility.userAgent(for: URL(string: "https://example.com")))
        XCTAssertNil(compatibility.userAgent(for: URL(string: "https://other.org")))
    }

    func testSafariIsTheDefaultAndIsntStored() {
        let compatibility = SiteCompatibility()
        compatibility.setIdentity(.firefox, forSite: "example.com")
        compatibility.setIdentity(.safari, forSite: "example.com")
        XCTAssertTrue(compatibility.identities.isEmpty)
    }

    func testOnlyWebPagesHaveASite() {
        XCTAssertNil(SiteCompatibility.site(of: URL(string: "file:///Users/me/page.html")))
        XCTAssertNil(SiteCompatibility.site(of: nil))
        XCTAssertEqual(SiteCompatibility.site(of: URL(string: "https://news.bbc.co.uk/")), "bbc.co.uk")
    }

    func testChoicesAreKeptPerProfile() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "SiteCompatibilityTests"))
        defaults.removePersistentDomain(forName: "SiteCompatibilityTests")
        SiteCompatibility(defaults: defaults, keyPrefix: "a.").setIdentity(.chrome, forSite: "example.com")

        XCTAssertEqual(SiteCompatibility(defaults: defaults, keyPrefix: "a.").identities, ["example.com": .chrome])
        XCTAssertTrue(SiteCompatibility(defaults: defaults, keyPrefix: "b.").identities.isEmpty)
    }

    func testIdentitiesNameTheirBrowser() {
        XCTAssertTrue(BrowserIdentity.chrome.userAgent?.contains("Chrome/") == true)
        XCTAssertTrue(BrowserIdentity.firefox.userAgent?.contains("Firefox/") == true)
        XCTAssertNil(BrowserIdentity.safari.userAgent)
    }
}

@MainActor
final class CrashRecoveryTests: XCTestCase {
    func testAPageThatCrashesAgainSoonIsntReloaded() {
        let tab = BrowserTab()
        let start = ContinuousClock.now
        XCTAssertFalse(tab.recordCrash(at: start))
        XCTAssertTrue(tab.recordCrash(at: start + .seconds(5)))
    }

    func testCrashesFarApartAreReloaded() {
        let tab = BrowserTab()
        let start = ContinuousClock.now
        XCTAssertFalse(tab.recordCrash(at: start))
        XCTAssertFalse(tab.recordCrash(at: start + .seconds(60)))
    }

    func testTheCrashErrorOffersAnotherBrowser() {
        let error = PageLoadError(kind: .crashed, url: URL(string: "https://example.com"))
        XCTAssertEqual(error.title, "This Page Keeps Crashing")
        XCTAssertEqual(error.symbolName, "exclamationmark.octagon")
    }
}

@MainActor
final class WebExtensionRuntimeTests: XCTestCase {
    func testServiceWorkerMessagePortAndRequestBlocking() async throws {
        try await exerciseRuntime(background: ["service_worker": "worker.js"])
    }

    func testBackgroundPageMessagePortAndRequestBlocking() async throws {
        try await exerciseRuntime(background: ["scripts": ["worker.js"], "preferred_environment": "document"])
    }

    func testCustomIdentifierPreservesPopupMessagingAndBlocking() async throws {
        try await exerciseRuntime(background: ["service_worker": "worker.js"],
                                  compatibilityID: "gighmmpiobklfepjocnamgkkbiglidom", applyCompatibility: false)
    }

    func testChromeCompatibilityPreservesPopupMessagingAndBlocking() async throws {
        for id in ["gighmmpiobklfepjocnamgkkbiglidom", "bgnkhhnnamicmpeenaelnjfhikgbkllg"] {
            try await exerciseRuntime(background: ["service_worker": "worker.js"], compatibilityID: id)
        }
    }

    func testRulePersistenceAcrossExtensionControllers() async throws {
        let profile = UUID()
        let directory = FileManager.default.temporaryDirectory.appending(path: profile.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try """
        {"manifest_version":3,"name":"Persistence","version":"1.0","description":"Rule lifetime test",
         "permissions":["declarativeNetRequest"],"action":{"default_popup":"page.html"}}
        """.write(to: directory.appending(path: "manifest.json"), atomically: true, encoding: .utf8)
        try "<!doctype html><title>Rules</title>".write(to: directory.appending(path: "page.html"),
                                                       atomically: true, encoding: .utf8)
        for first in [true, false] {
            let store = WebExtensionStore(defaults: nil, folder: nil, persistentID: profile, dataStore: .default())
            let bundle = try await WKWebExtension(resourceBaseURL: directory)
            let context = WKWebExtensionContext(for: bundle)
            context.uniqueIdentifier = profile.uuidString
            for permission in bundle.requestedPermissions {
                context.setPermissionStatus(.grantedExplicitly, for: permission)
            }
            try store.controller.load(context)
            defer { try? store.controller.unload(context) }
            let view = try XCTUnwrap(context.action(for: nil)?.popupWebView)
            try await waitUntil { view.title == "Rules" && !view.isLoading }
            let result = try await view.callAsyncJavaScript("""
                const api = browser.declarativeNetRequest;
                const rule = id => ({id, action:{type:'block'}, condition:{urlFilter:'||test'+id+'.invalid^'}});
                if (first) {
                    await api.updateDynamicRules({addRules:[rule(1)]});
                    await api.updateSessionRules({addRules:[rule(2)]});
                }
                return JSON.stringify([(await api.getDynamicRules()).map(r => r.id),
                                       (await api.getSessionRules()).map(r => r.id)]);
                """, arguments: ["first": first], contentWorld: .page)
            XCTAssertEqual(result as? String, first ? "[[1],[2]]" : "[[1],[]]")
            if !first, let data = await store.controller.dataRecord(ofTypes: WKWebExtensionController.allExtensionDataTypes,
                                                                   for: context) {
                await store.controller.removeData(ofTypes: WKWebExtensionController.allExtensionDataTypes, from: [data])
            }
        }
    }

    func testProfileStoreDisablesAndRestartsBackgroundWithoutLosingPermissions() async throws {
        let id = UUID().uuidString
        let suite = "dev.athas.browser.tests.lifecycle." + id
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appending(path: id)
        let directory = folder.appending(path: id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest = """
        {"manifest_version":3,"name":"Lifecycle Test","version":"1.0",
        "permissions":["storage"],"host_permissions":["https://example.invalid/*"],
        "background":{"service_worker":"worker.js"},"action":{"default_popup":"popup.html"}}
        """
        try manifest.write(to: directory.appending(path: "manifest.json"), atomically: true, encoding: .utf8)
        try """
        browser.runtime.onMessage.addListener(message => {
            if (message === 'background') return Promise.resolve('ready');
        });
        """.write(to: directory.appending(path: "worker.js"), atomically: true, encoding: .utf8)
        try "<!doctype html><title>Lifecycle test</title>".write(
            to: directory.appending(path: "popup.html"), atomically: true, encoding: .utf8)
        var record = InstalledExtension(id: id, source: .file, name: "Lifecycle Test", version: "1.0")
        record.grantedPermissions = ["storage"]
        record.deniedMatchPatterns = ["https://example.invalid/*"]
        defaults.set(try JSONEncoder().encode([record]), forKey: WebExtensionStore.storageKey)

        let store = WebExtensionStore(defaults: defaults, folder: folder, persistentID: nil, dataStore: .nonPersistent())
        let first = try await loadedContext(in: store, id: id)
        try await assertBackgroundResponds(first)
        let browser = BrowserModel(extensions: store)
        browser.open(first.baseURL.appending(path: "popup.html"), inNewTab: true)
        let view = try XCTUnwrap(browser.activeTab?.webView)
        try await waitUntil { !view.isLoading && view.title == "Lifecycle test" }
        let response = try await view.callAsyncJavaScript("return await browser.runtime.sendMessage('background');", contentWorld: .page)
        XCTAssertEqual(response as? String, "ready")
        browser.closeTab(try XCTUnwrap(browser.activeTabID))
        store.setEnabled(false, for: id)
        XCTAssertTrue(store.controller.extensionContexts.isEmpty)
        XCTAssertNil(store.contexts[id])

        store.setEnabled(true, for: id)
        await Task.yield()
        store.setEnabled(false, for: id)
        store.setEnabled(true, for: id)
        let restarted = try await loadedContext(in: store, id: id)
        XCTAssertFalse(restarted === first)
        XCTAssertEqual(store.controller.extensionContexts.count, 1)
        XCTAssertEqual(restarted.uniqueIdentifier, first.uniqueIdentifier)
        XCTAssertEqual(restarted.permissionStatus(for: .storage), .grantedExplicitly)
        XCTAssertEqual(restarted.permissionStatus(for: try WKWebExtension.MatchPattern(string: "https://example.invalid/*")),
                       .deniedExplicitly)
        try await assertBackgroundResponds(restarted)
        XCTAssertNil(store.backgroundErrors[id])
        await store.remove(id)
        XCTAssertTrue(store.controller.extensionContexts.isEmpty)
        XCTAssertTrue(store.installed.isEmpty)
    }

    private func loadedContext(in store: WebExtensionStore, id: String) async throws -> WKWebExtensionContext {
        for _ in 0..<100 {
            if let context = store.contexts[id] { return context }
            if store.loadErrors[id] != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try XCTUnwrap(store.contexts[id], store.loadErrors[id] ?? "Extension context did not load")
    }

    private func assertBackgroundResponds(_ context: WKWebExtensionContext) async throws {
        try await context.loadBackgroundContent()
        let action = try XCTUnwrap(context.action(for: nil))
        let popup = try XCTUnwrap(action.popupWebView)
        for _ in 0..<100 {
            if (try? await popup.evaluateJavaScript("Boolean(globalThis.browser?.runtime)")) as? Bool == true {
                let reply = try await popup.callAsyncJavaScript("return await browser.runtime.sendMessage('background');", contentWorld: .page)
                XCTAssertEqual(reply as? String, "ready")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("The extension popup did not load")
    }

    func testAdGuardPopupDoesNotBootstrapBeforeItsBackgroundIsReady() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in ["pages", "vendors"] {
            try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        let fixtures = [
            "manifest.json": """
            {"manifest_version":3,"name":"AdGuard popup timing fixture","version":"1",
             "background":{"service_worker":"worker.js"},"action":{"default_popup":"pages/popup.html"}}
            """,
            "worker.js": """
            let ready = false;
            browser.runtime.onMessage.addListener(message => {
                if (message?.handlerName === "app" && message.type === "getIsAppInitialized") {
                    return Promise.resolve(ready);
                }
            });
            setTimeout(() => { ready = true; }, 1500);
            """,
            "pages/popup.html": """
            <!doctype html><html><head></head><body><div id="root"></div><script src="../pages/popup.js"></script><script src="../runtime.js"></script><script src="../vendors/react.js"></script><script src="../vendors/mobx.js"></script></body></html>
            """,
            "pages/popup.js": """
            browser.runtime.sendMessage({ handlerName: "app", type: "getIsAppInitialized" }).then(ready => {
                document.body.dataset.booted = String(ready === true);
            });
            """,
            "runtime.js": "", "vendors/react.js": "", "vendors/mobx.js": ""
        ]
        for (path, source) in fixtures {
            try source.write(to: root.appending(path: path), atomically: true, encoding: .utf8)
        }
        let identifier = "bgnkhhnnamicmpeenaelnjfhikgbkllg"
        try ExtensionCompatibility.patch(directory: root, extensionID: identifier)
        try ExtensionCompatibility.patch(directory: root, extensionID: identifier)
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        let context = try await WKWebExtensionContext(for: WKWebExtension(resourceBaseURL: root))
        context.uniqueIdentifier = identifier
        try controller.load(context)
        defer { try? controller.unload(context) }
        let action = try XCTUnwrap(context.action(for: nil))
        let popup = try XCTUnwrap(action.popupWebView)
        var showedLoading = false
        var result: String?
        for _ in 0..<60 {
            if (try? await popup.evaluateJavaScript("Boolean(document.querySelector('[role=status]'))")) as? Bool == true {
                showedLoading = true
            }
            result = (try? await popup.evaluateJavaScript("document.body?.dataset.booted ?? ''")) as? String
            if let result, !result.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(showedLoading, "The first popup should show its progress while the worker starts")
        XCTAssertEqual(result, "true", "Some vendor code ran before the background became ready")
    }

    private func exerciseRuntime(background: [String: Any], compatibilityID: String? = nil, applyCompatibility: Bool = true) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                let body = request.hasPrefix("GET /test.html ")
                    ? "<body><script src='/allowed.js'></script><script src='/blocked.js'></script></body>"
                    : request.hasPrefix("GET /allowed.js ")
                        ? "document.body.dataset.allowed = 'yes';"
                        : "document.body.dataset.blocked = 'yes';"
                let type = request.hasPrefix("GET /test.html ") ? "text/html" : "text/javascript"
                let response = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n\(body)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        defer { listener.cancel() }
        for _ in 0..<40 {
            if let port = listener.port?.rawValue, port != 0 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let port = try XCTUnwrap(listener.port?.rawValue)
        XCTAssertNotEqual(port, 0)
        let origin = "http://127.0.0.1:\(port)"
        let manifest: [String: Any] = [
            "manifest_version": 3, "name": "Athas Runtime Test", "version": "1.0",
            "background": background, "permissions": ["declarativeNetRequest"],
            "declarative_net_request": ["rule_resources": [
                ["id": "one", "enabled": true, "path": "rules.json"],
                ["id": "two", "enabled": false, "path": "rules.json"]
            ]],
            "action": ["default_popup": "page.html"],
            "host_permissions": ["http://127.0.0.1/*"]
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: directory.appending(path: "manifest.json"))
        let files = [
            "page.html": "<!doctype html><script src='page.js'></script>",
            "rules.json": #"[{"id":100,"action":{"type":"block"},"condition":{"urlFilter":"||unused.example.invalid^"}}]"#,
            "worker.js": """
            browser.runtime.onMessage.addListener((message, sender, reply) => {
                if (message !== "ping") return;
                reply("pong");
            });
            browser.runtime.onMessage.addListener(message => {
                if (message === "promise") return new Promise(resolve => setTimeout(() => resolve("pong"), 25));
            });
            browser.runtime.onConnect.addListener(port => {
                port.onMessage.addListener(message => {
                    if (message === "ping") port.postMessage("pong");
                });
            });
            browser.runtime.onMessage.addListener((message, sender, reply) => {
                if (message.kind !== "rules") return;
                const rules = [{ id: 1, action: { type: "block" },
                    condition: { urlFilter: message.url, resourceTypes: ["script"] } }];
                const adGuard = browser.runtime.id === "bgnkhhnnamicmpeenaelnjfhikgbkllg";
                if (adGuard) rules.push({ id: 5, action: { type: "block" },
                    condition: { urlFilter: "*", domainType: "thirdParty", resourceTypes: ["csp_report"] } });
                const api = (adGuard ? chrome : browser).declarativeNetRequest;
                api.updateSessionRules({ addRules: rules }).then(async () => {
                    if (!(await api.getSessionRules()).some(rule => rule.id === 1)) {
                        reply("missing blocking rule");
                        return;
                    }
                    if (adGuard) {
                        const staticAPI = browser.declarativeNetRequest;
                        await staticAPI.updateEnabledRulesets({ enableRulesetIds: ["one"], disableRulesetIds: [] });
                        if (!(await staticAPI.getEnabledRulesets()).includes("one")) throw Error("Lost an existing ruleset");
                        await staticAPI.updateEnabledRulesets({ enableRulesetIds: ["two"], disableRulesetIds: ["one"] });
                        const enabled = await staticAPI.getEnabledRulesets();
                        if (!enabled.includes("two") || enabled.includes("one")) throw Error("Ignored an actual ruleset change");
                        let unknownRejected = false;
                        try {
                            await staticAPI.updateEnabledRulesets({ enableRulesetIds: ["missing"], disableRulesetIds: [] });
                        } catch (_) { unknownRejected = true; }
                        if (!unknownRejected) throw Error("Ignored an invalid ruleset ID");
                        try {
                            await api.updateSessionRules({ addRules: [{ id: 6, action: { type: "block" },
                                condition: { urlFilter: message.url, resourceTypes: ["invalid-test-type"] } }] });
                            reply("invalid ordinary rule was accepted");
                            return;
                        } catch (_) {}
                    }
                    reply("installed");
                }).catch(error => reply(String(error)));
                return true;
            });
            """,
            "page.js": """
            (async () => {
                const root = document.documentElement;
                try {
                    root.dataset.message = await browser.runtime.sendMessage("ping");
                    root.dataset.promise = String(await browser.runtime.sendMessage("promise"));
                    root.dataset.port = await new Promise((resolve, reject) => {
                        const port = browser.runtime.connect();
                        port.onMessage.addListener(resolve);
                        port.onDisconnect.addListener(() => reject(port.error || Error("Disconnected")));
                        port.postMessage("ping");
                    });
                    root.dataset.rules = await browser.runtime.sendMessage({
                        kind: "rules", url: "|\(origin)/blocked.js|"
                    });
                } catch (error) { root.dataset.error = String(error); }
            })();
            """
        ]
        for (name, source) in files { try source.write(to: directory.appending(path: name), atomically: true, encoding: .utf8) }
        if applyCompatibility, let compatibilityID {
            try ExtensionCompatibility.patch(directory: directory, extensionID: compatibilityID)
            try ExtensionCompatibility.patch(directory: directory, extensionID: compatibilityID)
        }
        let store = WebExtensionStore(defaults: nil, folder: nil, persistentID: nil, dataStore: .nonPersistent())
        let webExtension = try await WKWebExtension(resourceBaseURL: directory)
        let context = WKWebExtensionContext(for: webExtension)
        if let compatibilityID { context.uniqueIdentifier = compatibilityID }
        for permission in webExtension.requestedPermissions { context.setPermissionStatus(.grantedExplicitly, for: permission) }
        for pattern in webExtension.allRequestedMatchPatterns { context.setPermissionStatus(.grantedExplicitly, for: pattern) }
        try store.controller.load(context)
        defer { try? store.controller.unload(context) }
        // Opening the popup must also work with WebKit's on-demand background startup.
        let action = try XCTUnwrap(context.action(for: nil))
        let view = try XCTUnwrap(action.popupWebView)
        var result: [String: String] = [:]
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(125))
            result = (try? await view.evaluateJavaScript("({...document.documentElement.dataset})")) as? [String: String] ?? [:]
            if result["rules"] != nil || result["error"] != nil { break }
        }
        XCTAssertEqual(result["message"], "pong", "\(result) \(context.errors)")
        XCTAssertEqual(result["promise"], "pong", "\(result) \(context.errors)")
        XCTAssertEqual(result["port"], "pong", "\(result) \(context.errors)")
        XCTAssertEqual(result["rules"], "installed", "\(result) \(context.errors)")
        let pageConfiguration = WKWebViewConfiguration()
        pageConfiguration.websiteDataStore = store.controller.configuration.defaultWebsiteDataStore
        pageConfiguration.webExtensionController = store.controller
        let page = WKWebView(frame: .zero, configuration: pageConfiguration)
        page.load(URLRequest(url: try XCTUnwrap(URL(string: origin + "/test.html"))))
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(125))
            result = (try? await page.evaluateJavaScript("({...document.body.dataset})")) as? [String: String] ?? [:]
            if result["allowed"] == "yes", !page.isLoading { break }
        }
        XCTAssertEqual(result["allowed"], "yes")
        XCTAssertNil(result["blocked"], "A script matching the blocking rule executed")

        // The same URL must load again once the extension is unloaded.
        try store.controller.unload(context)
        page.reload()
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(125))
            result = (try? await page.evaluateJavaScript("({...document.body.dataset})")) as? [String: String] ?? [:]
            if result["blocked"] == "yes" { break }
        }
        XCTAssertEqual(result["blocked"], "yes", "The rule was still in effect after unloading the extension")
    }
}

/// Opt-in live check using unpacked Chrome Web Store packages supplied by the tester.
@MainActor
final class InstalledAdBlockerTests: XCTestCase {
    func testFirstNavigationWithInstalledRules() async throws {
        let server = try await startTestServer()
        defer { server.cancel() }
        let port = try XCTUnwrap(server.port?.rawValue)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/"))
        let id = UUID().uuidString
        let suite = "dev.athas.browser.tests.firstLoad." + id
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appending(path: id)
        let directory = folder.appending(path: id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try """
        {"manifest_version":3,"name":"First Load","description":"Test blocking on first load","version":"1.0",
         "permissions":["declarativeNetRequest"],"host_permissions":["<all_urls>"],
         "content_scripts":[{"matches":["<all_urls>"],"js":["start.js"],"run_at":"document_start"}],
         "declarative_net_request":{"rule_resources":[{"id":"ads","enabled":true,"path":"rules.json"}]}}
        """.write(to: directory.appending(path: "manifest.json"), atomically: true, encoding: .utf8)
        try """
        [{"id":1,"priority":1,"action":{"type":"block"},"condition":{"urlFilter":"/88/tag.min.js","resourceTypes":["script"]}}]
        """.write(to: directory.appending(path: "rules.json"), atomically: true, encoding: .utf8)
        try "document.addEventListener('DOMContentLoaded', () => document.body.dataset.injected = 'yes');"
            .write(to: directory.appending(path: "start.js"), atomically: true, encoding: .utf8)
        var record = InstalledExtension(id: id, source: .file, name: "First Load", version: "1.0")
        record.grantedPermissions = ["declarativeNetRequest"]
        record.grantedMatchPatterns = ["<all_urls>"]
        // Make the blocker load last, as in a profile with other enabled extensions.
        var records: [InstalledExtension] = []
        for index in 0..<100 {
            let other = folder.appending(path: "other-\(index)")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try #"{"manifest_version":3,"name":"Other","description":"Registration load fixture","version":"1.0"}"#
                .write(to: other.appending(path: "manifest.json"), atomically: true, encoding: .utf8)
            records.append(InstalledExtension(id: other.lastPathComponent, source: .file, name: "Other"))
        }
        defaults.set(try JSONEncoder().encode(records + [record]), forKey: WebExtensionStore.storageKey)

        let data = WKWebsiteDataStore.default()
        let store = WebExtensionStore(defaults: defaults, folder: folder, persistentID: nil, dataStore: data)
        let browser = BrowserModel(websiteDataStore: data, extensions: store)
        browser.open(url)
        try await waitUntil { browser.activeTab?.webView != nil }
        let view = try XCTUnwrap(browser.activeTab?.webView)
        let complete = try await waitFor(view, script: "document.body?.dataset.control && document.readyState === 'complete'", seconds: 10)
        XCTAssertTrue(complete)
        XCTAssertEqual(store.contexts.count, records.count + 1, "\(store.loadErrors)")
        let state = try await view.evaluateJavaScript("({...document.body.dataset})") as? [String: String]
        XCTAssertEqual(state?["control"], "loaded")
        XCTAssertEqual(state?["ad"], "blocked")
        XCTAssertEqual(state?["injected"], "yes")
    }

    func testAdGuardColdStart() async throws {
        guard let path = ProcessInfo.processInfo.environment["ATHAS_ADGUARD_BENCH"],
              let profile = UUID(uuidString: ProcessInfo.processInfo.environment["ATHAS_ADGUARD_PROFILE"] ?? "") else {
            throw XCTSkip("Supply a disposable extension folder and a test-only profile UUID.")
        }
        let id = "bgnkhhnnamicmpeenaelnjfhikgbkllg"
        let folder = URL(filePath: path)
        let bundle = try await WKWebExtension(resourceBaseURL: folder.appending(path: id))
        var record = InstalledExtension(id: id, source: .file, name: "AdGuard", version: bundle.version)
        record.grantedPermissions = bundle.requestedPermissions.map(\.rawValue)
        record.grantedMatchPatterns = bundle.allRequestedMatchPatterns.map(\.string)
        let suite = "dev.athas.browser.bench." + profile.uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try JSONEncoder().encode([record]), forKey: WebExtensionStore.storageKey)
        let server = try await startTestServer()
        defer { server.cancel() }
        let port = try XCTUnwrap(server.port?.rawValue)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/"))
        let data = WKWebsiteDataStore(forIdentifier: profile)
        let began = ContinuousClock.now
        let store = WebExtensionStore(defaults: defaults, folder: folder, persistentID: profile, dataStore: data)
        let browser = BrowserModel(websiteDataStore: data, extensions: store)
        let restore = ProcessInfo.processInfo.environment["ATHAS_ADGUARD_RESTORE"] == "1"
        if restore {
            browser.restoreSession(WindowSession(tabs: [TabSession(url: url, title: "First page", interactionState: nil)],
                                                 selectedIndex: 0))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        browser.window = window
        window.contentView = browser.activeTab?.contentView
        store.windows = { [weak browser] in browser.map { [$0] } ?? [] }
        store.didOpenWindow(browser)
        store.controller.didFocusWindow(browser.extensionWindow)
        defer { store.didCloseWindow(browser); window.close() }
        if !restore { browser.open(url) }
        try await waitUntil { browser.activeTab?.webView != nil }
        let view = try XCTUnwrap(browser.activeTab?.webView)
        await store.waitForRegistration()
        let context = try XCTUnwrap(store.contexts[id], "\(store.loadErrors)")
        print("BENCH registration", restore ? "restore" : "open", began.duration(to: .now))
        let first = try await waitFor(view, script: "document.body?.dataset.ad && document.body.dataset.control === 'loaded'", seconds: 15)
        let result = try await view.evaluateJavaScript("document.body.dataset.ad") as? String
        print("BENCH first", first, result ?? "missing", began.duration(to: .now))
        XCTAssertTrue(first)
        XCTAssertEqual(result, "blocked")
        let popup = try XCTUnwrap(context.action(for: browser.activeTab?.extensionTab)?.popupWebView)
        let ready = try await waitFor(popup, script: "!!document.querySelector('button.popup-header__button[title]') && !!document.querySelector('button .action__title')", seconds: 65)
        print("BENCH popup", ready, began.duration(to: .now))
        XCTAssertTrue(ready)
        let summary = try await popup.callAsyncJavaScript("""
            const api = browser.declarativeNetRequest;
            return JSON.stringify([await api.getEnabledRulesets(),(await api.getDynamicRules()).length,
                                   (await api.getSessionRules()).length]);
            """, contentWorld: .page)
        print("BENCH rules", summary ?? "")
        browser.open(url, inNewTab: true)
        let after = try XCTUnwrap(browser.activeTab?.webView)
        let filtered = try await waitFor(after, script: "document.body?.dataset.ad === 'blocked' && document.body.dataset.control === 'loaded'", seconds: 10)
        XCTAssertTrue(filtered)
    }

    func testAdGuardFirstPopupAndBlocking() async throws {
        try await verify("bgnkhhnnamicmpeenaelnjfhikgbkllg", isAdGuard: true)
    }

    func testAdBlockFirstPopupAndBlocking() async throws {
        try await verify("gighmmpiobklfepjocnamgkkbiglidom", isAdGuard: false)
    }

    private func verify(_ id: String, isAdGuard: Bool) async throws {
        guard let path = ProcessInfo.processInfo.environment["ATHAS_ADBLOCKER_FIXTURES"] else {
            throw XCTSkip("Set ATHAS_ADBLOCKER_FIXTURES to the directory containing unpacked extensions by ID.")
        }
        let fixture = URL(filePath: path).appending(path: id)
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.copyItem(at: fixture, to: temporary)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try ExtensionCompatibility.patch(directory: temporary, extensionID: id)
        let server = try await startTestServer()
        defer { server.cancel() }
        let port = try XCTUnwrap(server.port?.rawValue)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/"))
        let dataStoreID = UUID()
        let dataStore = WKWebsiteDataStore(forIdentifier: dataStoreID)
        addTeardownBlock {
            for _ in 0..<20 {
                do {
                    try await WKWebsiteDataStore.remove(forIdentifier: dataStoreID)
                    return
                } catch { try await Task.sleep(for: .milliseconds(150)) }
            }
        }
        let store = WebExtensionStore(defaults: nil, folder: nil, persistentID: dataStoreID, dataStore: dataStore)
        let browser = BrowserModel(websiteDataStore: dataStore, extensions: store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        browser.window = window
        window.contentView = browser.activeTab?.contentView
        store.windows = { [weak browser] in browser.map { [$0] } ?? [] }
        store.didOpenWindow(browser)
        store.controller.didFocusWindow(browser.extensionWindow)
        defer {
            store.didCloseWindow(browser)
            window.close()
        }

        // Prove the same resource can load before either extension is enabled.
        browser.open(url)
        let view = try XCTUnwrap(browser.activeTab?.webView)
        let unfiltered = try await waitFor(view, script: "document.body?.dataset.ad === 'loaded'", seconds: 10)
        XCTAssertTrue(unfiltered, "Control run must load the EasyList test script")

        let extensionBundle = try await WKWebExtension(resourceBaseURL: temporary)
        let context = WKWebExtensionContext(for: extensionBundle)
        context.uniqueIdentifier = id
        for permission in extensionBundle.requestedPermissions {
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        for pattern in extensionBundle.allRequestedMatchPatterns {
            context.setPermissionStatus(.grantedExplicitly, for: pattern)
        }
        XCTAssertTrue(store.controller.extensionContexts.isEmpty)
        try store.controller.load(context)
        defer { try? store.controller.unload(context) }
        XCTAssertEqual(store.controller.extensionContexts.count, 1)
        XCTAssertTrue(context.hasAccess(to: url, in: browser.activeTab?.extensionTab), "The test origin must be granted")

        let action = try XCTUnwrap(context.action(for: browser.activeTab?.extensionTab))
        let popup = try XCTUnwrap(action.popupWebView)
        let selector = isAdGuard
            ? "!!document.querySelector('button.popup-header__button[title]') && !!document.querySelector('button .action__title')"
            : "document.body?.innerText.includes('127.0.0.1') && !document.body.innerText.includes('Oops!')"
        let began = ContinuousClock.now
        let firstOpen = try await waitFor(popup, script: selector, seconds: 65)
        print("First popup ready: \(firstOpen) after \(began.duration(to: .now))")
        let summary = try? await popup.evaluateJavaScript("document.body?.innerText.slice(0, 220)")
        XCTAssertTrue(firstOpen, "The first popup did not finish: \(summary ?? "") \(context.errors.map(\.localizedDescription))")

        browser.open(url, inNewTab: true)
        let filteredView = try XCTUnwrap(browser.activeTab?.webView)
        let deadline = ContinuousClock.now + .seconds(35)
        var filtered = false
        while ContinuousClock.now < deadline {
            if try await waitFor(filteredView, script: "document.body?.dataset.ad === 'blocked' && document.body?.dataset.control === 'loaded'", seconds: 2) {
                filtered = true
                break
            }
            // A request sent during WebKit's ruleset compilation is not retroactively blocked.
            filteredView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        }
        let state = try? await filteredView.evaluateJavaScript("JSON.stringify({...document.body.dataset})")
        if !filtered {
            let rulesets = try? await popup.callAsyncJavaScript("return JSON.stringify(await browser.declarativeNetRequest.getEnabledRulesets());", contentWorld: .page)
            print("Enabled DNR rulesets: \(rulesets ?? "unavailable")")
            for error in context.errors { print("Extension context error: \(error as NSError)") }
        }
        XCTAssertTrue(filtered, "Expected the EasyList match to block and the control to load. Page: \(state ?? "") Errors: \(context.errors.map(\.localizedDescription))")
    }

    private func waitFor(_ view: WKWebView, script: String, seconds: Int) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if (try? await view.evaluateJavaScript("Boolean(\(script))")) as? Bool == true { return true }
            try await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    private func startTestServer() async throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                let html = request.hasPrefix("GET / ")
                let body = html ? """
                <!doctype html><body><script src="/control.js"></script>
                <script src="/88/tag.min.js" onerror="document.body.dataset.ad='blocked'"></script>
                </body>
                """ : request.hasPrefix("GET /control.js ")
                    ? "document.body.dataset.control = 'loaded';"
                    : "document.body.dataset.ad = 'loaded';"
                let type = html ? "text/html" : "text/javascript"
                let response = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n\(body)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        for _ in 0..<80 {
            if let port = listener.port?.rawValue, port != 0 { return listener }
            try await Task.sleep(for: .milliseconds(25))
        }
        listener.cancel()
        throw URLError(.cannotConnectToHost)
    }
}

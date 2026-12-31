import AppKit
import WebKit

/// WebKit exposes inspectability publicly, but these hooks for its local Inspector use private API.
/// Every selector is checked first, so the Inspector just stays unavailable if WebKit changes.
@MainActor
enum WebInspector {
    /// Adds Inspect Element to the page's context menu.
    static func enableDeveloperExtras(in configuration: WKWebViewConfiguration) {
        let preferences = configuration.preferences
        guard preferences.responds(to: NSSelectorFromString("_setDeveloperExtrasEnabled:")) else { return }
        preferences.setValue(true, forKey: "developerExtrasEnabled")
    }

    /// Opens the Inspector docked in the page, or in its own window if that's where the user last put it.
    static func show(for webView: WKWebView) {
        let showSelector = NSSelectorFromString("show")
        guard webView.isInspectable, let inspector = inspector(for: webView), inspector.responds(to: showSelector) else {
            NSSound.beep()
            return
        }
        inspector.perform(showSelector)
        
        Task { [weak inspector] in
            for _ in 0..<40 {
                guard let inspector else { return }
                
                if let frontend = frontend(for: inspector) {
                    enhance(frontend)
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// Whether the Inspector is open for the page, docked or in its own window.
    static func isOpen(for webView: WKWebView) -> Bool {
        guard let inspector = inspector(for: webView),
              inspector.responds(to: NSSelectorFromString("isConnected")) else { return false }
        return inspector.value(forKey: "isConnected") as? Bool ?? false
    }

    static func dockedView(for webView: WKWebView) -> NSView? {
        guard let parent = webView.superview, parent.subviews.count > 1,
              let inspector = inspector(for: webView),
              let frontend = frontend(for: inspector), frontend.superview === parent else { return nil }
        enhance(frontend)
        return frontend
    }

    private static func frontend(for inspector: NSObject) -> WKWebView? {
        guard inspector.responds(to: NSSelectorFromString("inspectorWebView")) else { return nil }
        return inspector.value(forKey: "inspectorWebView") as? WKWebView
    }

    private static func inspector(for webView: WKWebView) -> NSObject? {
        let inspectorSelector = NSSelectorFromString("_inspector")
        guard webView.responds(to: inspectorSelector) else { return nil }
        return webView.perform(inspectorSelector)?.takeUnretainedValue() as? NSObject
    }
}

extension WebInspector {
    private static let enhancedFrontends = NSHashTable<WKWebView>.weakObjects()

    private static func enhance(_ frontend: WKWebView) {
        guard !enhancedFrontends.contains(frontend) else { return }
        enhancedFrontends.add(frontend)
        
        Task { [weak frontend] in
            for _ in 0..<40 {
                guard let frontend else { return }
                
                if (try? await frontend.callAsyncJavaScript(inspectorEnhancements, arguments: [
                    "labels": [
                        "payload": String(localized: "Payload"),
                        "query": String(localized: "Query Parameters"),
                        "form": String(localized: "Form Data"),
                        "json": String(localized: "JSON Request Body"),
                        "body": String(localized: "Request Body"),
                        "response": String(localized: "JSON Response"),
                        "parsed": String(localized: "View Parsed"),
                        "source": String(localized: "View Source"),
                        "encoded": String(localized: "View URL-encoded"),
                        "decoded": String(localized: "View Decoded"),
                        "copyValue": String(localized: "Copy Value"),
                        "copyPath": String(localized: "Copy Property Path"),
                        "copyObject": String(localized: "Copy Object"),
                        "copyRow": String(localized: "Copy Row"),
                        "loading": String(localized: "Reading response…"),
                        "unavailable": String(localized: "No JSON response available."),
                        "empty": String(localized: "No query parameters or request body."),
                    ],
                ], contentWorld: .page)) as? Bool == true { return }
                
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    // This executes in the Inspector frontend. Request data stays inside WebKit.
    private static let inspectorEnhancements = #"""
    const inspector = globalThis.WI;
    const detail = inspector?.NetworkResourceDetailView?.prototype;
    const tabBar = document.querySelector(".tab-bar > .tabs");
    if (!detail || !tabBar || !inspector.ContentView ||
        typeof detail.createDetailNavigationItem !== "function" ||
        typeof detail.showContentViewForIdentifier !== "function")
        return false;

    if (document.getElementById("athas-inspector-style"))
        return true;

    // WebKit uses this variable for the toolbar and for the content offset below it.
    const tabBarHeight = getComputedStyle(document.body).getPropertyValue("--tab-bar-height").trim();
    if (tabBarHeight)
        document.body.style.setProperty("--tab-bar-height", "calc(" + tabBarHeight + " + 4px)");

    const style = document.createElement("style");
    style.id = "athas-inspector-style";
    style.textContent = /* css */ `
        body.mac-platform .tab-bar {
            --tab-bar-background: color-mix(in srgb, Canvas 93%, CanvasText);
            background-image: linear-gradient(110deg,
                light-dark(#dbe9f452, #53667c30),
                light-dark(#ffffff50, #ffffff09) 48%,
                light-dark(#e8e1f339, #66617a22));
        }
        @supports (backdrop-filter: blur(1px)) {
            body.mac-platform .tab-bar {
                --tab-bar-background: color-mix(in srgb, Canvas 76%, transparent);
                backdrop-filter: blur(16px) saturate(1.25);
            }
        }
        @media (prefers-reduced-transparency: reduce) {
            body.mac-platform .tab-bar {
                --tab-bar-background: color-mix(in srgb, Canvas 93%, CanvasText);
                background-image: none;
                backdrop-filter: none;
            }
        }
        body.mac-platform .tab-bar > .tabs > .item {
            --tab-item-background: transparent;
            border-color: transparent !important;
            border-radius: 12px;
            isolation: isolate;
        }
        body.mac-platform .tab-bar > .tabs > .item:not(.pinned) {
            padding-inline: 6px;
        }
        body.mac-platform .tab-bar > .tabs:not(.calculate-width) > .item:not(.pinned) {
            flex-grow: 0;
        }
        body.mac-platform .tab-bar > .tabs:not(.calculate-width, .static-layout)
            > .item:not(.pinned) ~ .item.pinned:nth-child(1 of .item.pinned:not(.hidden)) {
            margin-inline-start: auto;
        }
        body.mac-platform .tab-bar > .tabs > .item > .icon {
            width: 14px;
            height: 14px;
            min-width: 14px;
            min-height: 14px;
        }
        body.mac-platform .tab-bar > .tabs > .item > .name {
            margin-inline-start: 4px;
        }
        body.mac-platform .tab-bar > .tabs > .item:not(.disabled).selected,
        body.mac-platform .tab-bar > .tabs:not(.animating) > .item:not(.selected, .disabled):hover {
            --tab-item-background: transparent;
        }
        body.mac-platform .tab-bar > .tabs > .item:not(.disabled).selected::before,
        body.mac-platform .tab-bar > .tabs > .item:not(.disabled):hover::before {
            content: "";
            position: absolute;
            inset: 3px 1px;
            border-radius: 10px;
            z-index: -1;
            pointer-events: none;
            background: color-mix(in srgb, CanvasText 9%, Canvas);
        }
        body.mac-platform .tab-bar > .tabs > .item:not(.disabled).selected::before {
            background: light-dark(#dce6f1, #ffffff26);
            box-shadow: inset 0 0 0 1px light-dark(#a5b8cc85, #ffffff20),
                        0 1px 2px light-dark(#2637481f, #00000052);
        }
        body.mac-platform .tab-bar > .tabs > .item:not(.disabled).selected {
            color: CanvasText;
            font-weight: 600;
        }
        .content-view.athas-request-payload, .content-view.athas-response-preview {
            position: absolute;
            inset: 0;
            min-height: 0;
            min-width: 0;
            overflow: hidden;
        }
        .athas-inspector-scroll {
            position: absolute;
            inset: 0;
            overflow: auto;
            overscroll-behavior: contain;
            padding: 14px;
            user-select: text;
            -webkit-user-select: text;
        }
        .athas-request-payload details + details, .athas-request-payload details + section { margin-top: 14px; }
        .athas-request-payload summary,
        .athas-response-preview summary { font-weight: 600; }
        .athas-request-payload h3, .athas-response-preview h3 { margin: 0 0 8px; font-size: 12px; }
        .athas-payload-actions { display: inline-flex; gap: 6px; margin-inline-start: 10px; font-weight: 400; }
        .athas-payload-actions button {
            color: CanvasText;
            background: color-mix(in srgb, CanvasText 6%, Canvas);
            border: 1px solid color-mix(in srgb, CanvasText 16%, transparent);
            border-radius: 6px;
            padding: 2px 7px;
            font: inherit;
        }
        .athas-payload-actions button:hover { background: color-mix(in srgb, CanvasText 12%, Canvas); }
        .athas-payload-actions button[hidden] { display: none; }
        .athas-payload-value { margin-block-start: 8px; }
        .athas-request-payload table { width: 100%; border-collapse: collapse; table-layout: fixed; }
        .athas-request-payload td { padding: 4px 8px; vertical-align: top; }
        .athas-request-payload tr:nth-child(even) { background: color-mix(in srgb, CanvasText 4%, transparent); }
        .athas-request-payload td:first-child { width: 28%; font-weight: 600; }
        .athas-request-payload td, .athas-request-payload pre,
        .athas-json-tree { white-space: pre-wrap; overflow-wrap: anywhere; }
        .athas-json-tree { margin-inline: -14px; font-family: ui-monospace, monospace; line-height: 1.55; }
        .athas-json-row {
            box-sizing: border-box;
            padding-inline: var(--athas-json-indent) 14px;
        }
        .athas-json-row:hover, .athas-request-payload tr:hover {
            background: color-mix(in srgb, CanvasText 7%, transparent);
        }
        .athas-json-tree summary {
            font-weight: 400;
            cursor: pointer;
            white-space: nowrap;
            overflow: hidden;
            text-overflow: ellipsis;
        }
        .athas-json-summary { color: color-mix(in srgb, CanvasText 78%, Canvas); }
        .athas-json-tree .athas-json-string { color: light-dark(#a02920, #ffa895); }
        .athas-json-tree .athas-json-literal { color: light-dark(#204ba0, #a1bcff); }
    `;
    document.head.append(style);

    const identifier = "athas-payload";
    const createItem = detail.createDetailNavigationItem;
    detail.createDetailNavigationItem = function(id, ...args) {
        const item = createItem.call(this, id, ...args);
        if (id === "security")
            createItem.call(this, identifier, labels.payload);
        return item;
    };

    function appendText(parent, tag, text) {
        const element = document.createElement(tag);
        element.textContent = text;
        parent.append(element);
        return element;
    }

    function section(parent, name) {
        const container = document.createElement("section");
        parent.append(container);
        appendText(container, "h3", name);
        return container;
    }

    function parseJSON(text) {
        // Some servers prefix their JSON with a guard line. Only strip it for this
        // display mode, and only parse the remainder as JSON data.
        const content = text.replace(/^\uFEFF/, "").replace(/^\)\]\}'[,\t ]*\r?\n/, "");
        try { return {value: JSON.parse(content)}; } catch { return null; }
    }

    function copyMenu(element, items) {
        element.addEventListener("contextmenu", (event) => {
            const host = globalThis.InspectorFrontendHost;
            if (!inspector.ContextMenu?.createFromEvent || !host?.copyText) return;
            const menu = inspector.ContextMenu.createFromEvent(event);
            for (const [label, text] of items)
                menu.appendItem(label, () => host.copyText(text()));
        });
    }

    function jsonCopyMenu(element, path, value) {
        const items = [
            [labels.copyValue, () => typeof value === "string" ? value : JSON.stringify(value)],
            [labels.copyPath, () => path],
        ];
        if (value !== null && typeof value === "object")
            items.push([labels.copyObject, () => JSON.stringify(value, null, 2)]);
        copyMenu(element, items);
    }

    function summarizeJSON(value, depth = 0) {
        if (value === null || typeof value !== "object") {
            if (typeof value === "string" && value.length > 60)
                return JSON.stringify(value.slice(0, 60) + "…");
            return JSON.stringify(value);
        }

        const array = Array.isArray(value);
        const start = array ? "[" : "{";
        const end = array ? "]" : "}";
        if (depth >= 2)
            return start + "…" + end;

        const limit = depth === 0 ? 5 : 3;
        const parts = [];
        for (const key in value) {
            if (!Object.hasOwn(value, key)) continue;
            if (parts.length === limit) {
                parts.push("…");
                break;
            }
            const name = array ? "" : JSON.stringify(key.length > 36 ? key.slice(0, 36) + "…" : key) + ": ";
            parts.push(name + summarizeJSON(value[key], depth + 1));
        }
        return start + parts.join(", ") + end;
    }

    function jsonTree(parent, value) {
        const tree = document.createElement("div");
        tree.className = "athas-json-tree";
        parent.append(tree);

        function formatRow(row, depth, path, value) {
            row.className = "athas-json-row";
            row.style.setProperty("--athas-json-indent", (26 + depth * 16) + "px");
            jsonCopyMenu(row, path, value);
        }

        function node(parent, key, value, path, depth = 0) {
            const name = key === null ? "" : key + ": ";
            if (value === null || typeof value !== "object") {
                const line = appendText(parent, "div", name);
                formatRow(line, depth, path, value);
                appendText(line, "span", JSON.stringify(value)).className =
                    typeof value === "string" ? "athas-json-string" : "athas-json-literal";
                return;
            }

            const group = document.createElement("details");
            parent.append(group);
            const array = Array.isArray(value);
            const summary = appendText(group, "summary", name);
            formatRow(summary, depth, path, value);
            appendText(summary, "span", summarizeJSON(value)).className = "athas-json-summary";
            function populate() {
                if (!group.open) return;
                group.removeEventListener("toggle", populate);
                const children = document.createElement("div");
                children.className = "athas-json-children";
                group.append(children);
                for (const [key, item] of Object.entries(value)) {
                    const suffix = array ? "[" + key + "]" :
                        /^[A-Za-z_$][\w$]*$/.test(key) ? "." + key : "[" + JSON.stringify(key) + "]";
                    node(children, key, item, path + suffix, depth + 1);
                }
            }
            if (depth === 0) {
                group.open = true;
                populate();
            } else {
                group.addEventListener("toggle", populate);
            }
        }
        node(tree, null, value, "$");
    }

    function payloadSection(parent, name, raw, renderParsed, renderEncoded = null) {
        const group = document.createElement("details");
        group.open = true;
        const heading = appendText(group, "summary", name);
        const actions = document.createElement("span");
        actions.className = "athas-payload-actions";
        heading.append(actions);
        const toggleSource = appendText(actions, "button", labels.source);
        const toggleEncoding = renderEncoded ? appendText(actions, "button", labels.encoded) : null;
        const body = document.createElement("div");
        body.className = "athas-payload-value";
        group.append(body);
        parent.append(group);

        let source = false;
        let encoded = false;
        function update() {
            toggleSource.textContent = source ? labels.parsed : labels.source;
            if (toggleEncoding) {
                toggleEncoding.hidden = source;
                toggleEncoding.textContent = encoded ? labels.decoded : labels.encoded;
            }
            body.replaceChildren();
            if (source)
                appendText(body, "pre", raw);
            else
                (encoded ? renderEncoded : renderParsed)(body);
        }
        toggleSource.addEventListener("click", (event) => {
            event.preventDefault();
            source = !source;
            update();
        });
        toggleEncoding?.addEventListener("click", (event) => {
            event.preventDefault();
            encoded = !encoded;
            update();
        });
        update();
    }

    function renderFields(parent, pairs) {
        const table = document.createElement("table");
        for (const [key, value] of pairs) {
            const row = table.insertRow();
            row.insertCell().textContent = key;
            row.insertCell().textContent = value;
            copyMenu(row, [[labels.copyValue, () => value], [labels.copyRow, () => key + "\t" + value]]);
        }
        parent.append(table);
    }

    function urlFields(parent, name, raw) {
        const decoded = new URLSearchParams(raw);
        if (!decoded.size) return;
        const encoded = raw.split("&").filter(Boolean).map((part) => {
            const equals = part.indexOf("=");
            return equals < 0 ? [part, ""] : [part.slice(0, equals), part.slice(equals + 1)];
        });
        payloadSection(parent, name, raw, (body) => renderFields(body, decoded),
            (body) => renderFields(body, encoded));
    }

    class ScrollableInspectorView extends inspector.ContentView {
        constructor(resource, className) {
            super(resource);
            this.element.classList.add(className);
            this.scrollArea = document.createElement("div");
            this.scrollArea.className = "athas-inspector-scroll";
            this.scrollArea.tabIndex = 0;
            this.element.append(this.scrollArea);
        }

        get scrollableElements() { return [this.scrollArea]; }
    }

    class PayloadView extends ScrollableInspectorView {
        constructor(resource) {
            super(resource, "athas-request-payload");
        }

        attached() {
            super.attached();
            this.refresh();
        }

        async refresh() {
            const resource = this.representedObject;
            const root = document.createDocumentFragment();
            urlFields(root, labels.query, resource.urlComponents?.queryString || "");

            const body = resource.requestData;
            if (typeof body === "string" && body.length) {
                const contentType = resource.requestDataContentType || "";
                const mime = contentType.split(";", 1)[0].trim().toLowerCase();
                if (mime === "application/x-www-form-urlencoded") {
                    urlFields(root, labels.form, body);
                } else if (mime === "multipart/form-data") {
                    try {
                        const form = await new Response(body, {headers: {"Content-Type": contentType}}).formData();
                        payloadSection(root, labels.form, body, (parent) => renderFields(parent,
                            Array.from(form, ([key, value]) => [key, typeof value === "string" ? value : value.name])));
                    } catch {
                        appendText(section(root, labels.body), "pre", body);
                    }
                } else {
                    const json = parseJSON(body);
                    if (json)
                        payloadSection(root, labels.json, body, (parent) => jsonTree(parent, json.value));
                    else
                        appendText(section(root, labels.body), "pre", body);
                }
            }
            if (!root.firstChild)
                appendText(root, "p", labels.empty);
            this.scrollArea.replaceChildren(root);
        }
    }

    class ParsedResponseView extends ScrollableInspectorView {
        constructor(resource, onParsed) {
            super(resource, "athas-response-preview");
            const result = appendText(this.scrollArea, "div", labels.loading);
            this.load(resource, result, onParsed);
        }

        async load(resource, result, onParsed) {
            let raw;
            try {
                const {rawContent, rawBase64Encoded} = await resource.requestContent();
                if (typeof rawContent === "string" && !rawBase64Encoded)
                    raw = rawContent;
            } catch {}
            const parsed = raw === undefined ? null : parseJSON(raw);
            this.hasJSON = Boolean(parsed);
            if (parsed) {
                result.remove();
                payloadSection(this.scrollArea, labels.response, raw, (parent) => jsonTree(parent, parsed.value));
                onParsed();
            } else {
                result.textContent = labels.unavailable;
            }
        }
    }

    const showContent = detail.showContentViewForIdentifier;
    const payloadViews = new WeakMap();
    const previewButtons = new WeakMap();

    function updatePreviewButton(view, visible) {
        const browser = view._contentBrowser;
        const navigation = browser?.navigationBar;
        if (!navigation || !inspector.ButtonNavigationItem) return;

        let state = previewButtons.get(view);
        if (!state && visible) {
            const button = new inspector.ButtonNavigationItem("athas-parse-response", labels.parsed);
            button.element.classList.add("athas-parse-response");
            state = {button};
            button.addEventListener(inspector.ButtonNavigationItem.Event.Clicked, () => {
                if (browser.currentContentView === state.parsed) {
                    browser.showContentView(state.source);
                    button.label = labels.parsed;
                } else {
                    state.source = browser.currentContentView;
                    state.parsed ||= new ParsedResponseView(view.representedObject, () => {
                        if (browser.currentContentView === state.parsed)
                            button.hidden = true;
                    });
                    browser.showContentView(state.parsed);
                    button.label = labels.source;
                    button.hidden = Boolean(state.parsed.hasJSON);
                }
            });
            previewButtons.set(view, state);
            navigation.addNavigationItem(button);
        }
        if (state) {
            state.button.hidden = !visible;
            state.button.label = labels.parsed;
        }
    }

    detail.showContentViewForIdentifier = function(id) {
        if (id !== identifier || !this._contentBrowser) {
            const result = showContent.call(this, id);
            updatePreviewButton(this, id === "preview");
            return result;
        }

        updatePreviewButton(this, false);
        let view = payloadViews.get(this);
        if (!view) {
            view = new PayloadView(this.representedObject);
            payloadViews.set(this, view);
        }
        this._contentBrowser.showContentView(view);
        this._contentViewCookie = null;
    };

    return true;
    """#
}

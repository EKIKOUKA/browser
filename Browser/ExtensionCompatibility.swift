import Foundation

/// Adapts the Chrome APIs used by extensions with a known WebKit compatibility issue.
enum ExtensionCompatibility: Sendable {
    static let scriptName = "__browser_compat.js"
    static let backgroundWrapperName = "__browser_background.js"

    static let script = #"""
    (() => {
      const namespaces = [globalThis.chrome, globalThis.browser].filter(Boolean);
      if (!namespaces.length) return;
      const isAdBlock = namespaces.some((namespace) => namespace.runtime?.id === "gighmmpiobklfepjocnamgkkbiglidom");
      const isAdGuard = namespaces.some((namespace) => namespace.runtime?.id === "bgnkhhnnamicmpeenaelnjfhikgbkllg");
      if (!isAdBlock && !isAdGuard) return;
      // Several content-script groups may inject this file into the same extension world.
      const installed = Symbol.for("dev.athas.browser.extensionCompatibility");
      if (globalThis[installed]) return;
      if (isAdGuard) {
        const logError = console.error.bind(console);
        console.error = (...args) => {
          const startup = args.findIndex((arg) =>
            typeof arg === "string" && arg.includes("TsWebExtension.innerStart") && arg.includes("failed"));
          if (startup >= 0) {
            const detail = args[startup + 1];
            return logError("AdGuard startup: " + String(detail?.message ?? detail));
          }
          return logError(...args);
        };
      }
      const event = () => {
        const listeners = new Set();
        return {
          addListener: (listener) => listeners.add(listener),
          removeListener: (listener) => listeners.delete(listener),
          hasListener: (listener) => listeners.has(listener),
          hasListeners: () => listeners.size > 0,
        };
      };
      // Chrome's APIs take a callback or return a promise.
      const answer = (value, callback) => {
        if (typeof callback === "function") { setTimeout(() => callback(value)); return undefined; }
        return Promise.resolve(value);
      };
      const lastArgument = (args) => args.length && typeof args[args.length - 1] === "function" ? args[args.length - 1] : undefined;
      // Optional listeners used by the ad blockers during initialization. WebKit
      // delivers its supported events directly, including all runtime messages.
      const optionalEvents = {
        webNavigation: ["onCreatedNavigationTarget", "onTabReplaced", "onHistoryStateUpdated", "onReferenceFragmentUpdated"],
        tabs: ["onReplaced", "onHighlighted", "onAttached", "onDetached", "onZoomChange"],
        windows: ["onBoundsChanged"],
        runtime: isAdGuard ? ["onUpdateAvailable"] : [],
      };
      const constants = (values) => () => Object.freeze(Object.fromEntries(values.map((value) => [value.toUpperCase(), value])));
      // Parts of an area WebKit doesn't have: the storage an administrator's policy fills, and the constants Chrome
      // names its string values with.
      const areas = {
        webRequest: {
          ResourceType: constants(["main_frame", "sub_frame", "stylesheet", "script", "image", "font",
                                   "object", "xmlhttprequest", "ping", "media", "websocket", "other"]),
        },
        declarativeNetRequest: {
          ResourceType: constants(["main_frame", "sub_frame", "stylesheet", "script", "image", "font",
            "object", "xmlhttprequest", "ping", "csp_report", "media", "websocket", "webtransport",
            "webbundle", "other"]),
          DomainType: () => Object.freeze({ FIRST_PARTY: "firstParty", THIRD_PARTY: "thirdParty" }),
          HeaderOperation: constants(["append", "set", "remove"]),
          RuleActionType: () => Object.freeze({ BLOCK: "block", REDIRECT: "redirect", ALLOW: "allow",
            UPGRADE_SCHEME: "upgradeScheme", MODIFY_HEADERS: "modifyHeaders", ALLOW_ALL_REQUESTS: "allowAllRequests" }),
        },
        scripting: { ExecutionWorld: constants(["ISOLATED", "MAIN"]) },
        tabs: { TabStatus: constants(["unloaded", "loading", "complete"]), TAB_ID_NONE: () => -1 },
        windows: {
          WindowType: constants(["normal", "popup", "panel", "app", "devtools"]),
          WindowState: constants(["normal", "minimized", "maximized", "fullscreen", "locked-fullscreen"]),
          WINDOW_ID_NONE: () => -1, WINDOW_ID_CURRENT: () => -2,
        },
        contextMenus: {
          ContextType: constants(["all", "page", "frame", "selection", "link", "editable", "image", "video", "audio",
                                  "launcher", "browser_action", "page_action", "action"]),
          ItemType: constants(["normal", "checkbox", "radio", "separator"]),
        },
        storage: {
          managed: () => ({
            get: (...args) => answer({}, lastArgument(args)),
            getBytesInUse: (...args) => answer(0, lastArgument(args)),
            onChanged: event(),
          }),
        },
      };
      const setCompatibilityProperty = (target, key, value) => {
        try { Object.defineProperty(target, key, { value, configurable: true, writable: true }); } catch {}
      };
      const patchWebRequestEvent = (event) => {
        const addListener = event.addListener.bind(event);
        setCompatibilityProperty(event, "addListener", (listener, filter, ...options) => {
          if (!Array.isArray(filter?.urls)) return addListener(listener, filter, ...options);
          const urls = filter.urls.filter((url) => typeof url !== "string" || !/^wss?:[/][/]/i.test(url));
          if (filter.urls.length && !urls.length) return;
          return addListener(listener, { ...filter, urls }, ...options);
        });
      };
      const isUnsupportedAdGuardRule = (rule, error) => {
        const resourceTypeError = /resourceTypes.*invalid/i.test(error);
        const resourceTypes = rule?.condition?.resourceTypes;
        const matchesOnly = (type) => resourceTypes?.length === 1 && resourceTypes[0] === type;
        if (rule?.action?.type === "redirect") {
          return /regexFilter.*not a supported regular expression/i.test(error) ||
            (resourceTypeError && matchesOnly("object"));
        }
        // This specific rule suppresses third-party CSP reports. Ordinary
        // blocking rules and other errors must still go through WebKit.
        return rule?.id === 5 && rule.action?.type === "block" &&
          rule.condition?.domainType === "thirdParty" && rule.condition?.urlFilter === "*" &&
          resourceTypeError && matchesOnly("csp_report");
      };

      const adaptAdGuardEnabledRulesets = (updateRulesets, getEnabledRulesets) => {
        return (update, ...args) => {
          // Preserve WebKit's validation and callback contract. Only skip a
          // request to enable rule sets that WebKit confirms are already on.
          if (args.length || !update || !Array.isArray(update.enableRulesetIds) ||
              !update.enableRulesetIds.length || !Array.isArray(update.disableRulesetIds) ||
              update.disableRulesetIds.length ||
              Object.keys(update).some(key => key !== "enableRulesetIds" && key !== "disableRulesetIds") ||
              new Set(update.enableRulesetIds).size !== update.enableRulesetIds.length ||
              update.enableRulesetIds.some(id => typeof id !== "string")) {
            return updateRulesets(update, ...args);
          }
          return (async () => {
            let enabled;
            try { enabled = await getEnabledRulesets(); } catch {}
            if (Array.isArray(enabled) && update.enableRulesetIds.every(id => enabled.includes(id))) {
              globalThis.__athasAdGuardTrace?.("skipped unchanged static rule selection (" + update.enableRulesetIds.length + " enabled)");
              return;
            }
            return updateRulesets(update);
          })();
        };
      };

      // Persist only exact WebKit rejections. Never replay a session rule, its
      // permissions or its tab IDs from an earlier browser process.
      // Key order may differ after WebKit serializes a rule. Array order is significant.
      const ruleKey = rule => JSON.stringify(rule, (_, value) =>
        value && typeof value === "object" && !Array.isArray(value)
          ? Object.fromEntries(Object.keys(value).sort().map(key => [key, value[key]])) : value);
      const cacheKey = "__athasRejectedDNR_v1";
      const cacheVersion = "__ATHAS_WEBKIT_BUILD__";
      const rejectionKind = message => /regexFilter.*not a supported regular expression/i.test(message)
        ? "regexFilter is not a supported regular expression" : "resourceTypes invalid";
      const rejectionCache = async () => {
        const storage = globalThis.browser?.storage?.local;
        const rejected = new Map();
        try {
          const entry = (await storage.get(cacheKey))[cacheKey];
          if (entry?.version === cacheVersion && Array.isArray(entry.rules)) {
            for (const [rule, reason] of entry.rules.slice(-24)) {
              if (typeof rule === "string" && typeof reason === "string") rejected.set(rule, reason);
            }
          }
        } catch {}
        return { storage, rejected };
      };
      let cache;
      const adaptAdGuardSessionRules = (updateSessionRules) => {
        const updateCompatibleRules = async (update) => {
          const started = performance.now();
          let addRules = update?.addRules;
          if (!Array.isArray(addRules) || !addRules.length) return updateSessionRules(update);
          const { storage, rejected } = await (cache ??= rejectionCache());
          const pending = [];
          addRules = addRules.filter(rule => {
            if (rule?.action?.type !== "redirect" && rule?.id !== 5) return true;
            const reason = rejected.get(ruleKey(rule));
            return !reason || !isUnsupportedAdGuardRule(rule, reason);
          });
          const hits = update.addRules.length - addRules.length;
          let omitted = 0;
          for (;;) {
            const attemptStarted = performance.now();
            try {
              const result = await updateSessionRules({ ...update, addRules });
              if (pending.length) {
                for (const [key, reason] of pending) rejected.set(key, reason);
                const rules = [...rejected].slice(-24);
                try { await storage.set({ [cacheKey]: { version: cacheVersion, rules } }); } catch {}
              }
              if (omitted + hits) console.warn("AdGuard omitted unsupported rules: " + (omitted + hits));
              const finished = performance.now();
              globalThis.__athasAdGuardTrace?.("session rules applied in " + Math.round(finished - started) +
                " ms; final WebKit call " + Math.round(finished - attemptStarted) + " ms; retries " + omitted + "; cached " + hits + "; submitted " + addRules.length);
              return result;
            } catch (error) {
              const message = String(error);
              const index = /rule at index ([0-9]+)/i.exec(message)?.[1];
              const rule = index === undefined ? undefined : addRules?.[Number(index)];
              if (omitted >= 24 || !isUnsupportedAdGuardRule(rule, message)) throw error;
              globalThis.__athasAdGuardTrace?.("rejected id " + rule.id + ": " + rejectionKind(message));
              pending.push([ruleKey(rule), rejectionKind(message)]);
              addRules = addRules.filter((_, ruleIndex) => ruleIndex !== Number(index));
              omitted += 1;
            }
          }
        };
        return (update, ...args) => args.length
          ? updateSessionRules(update, ...args)
          : updateCompatibleRules(update);
      };

      const patchedAreas = new WeakMap();
      const patchedEvents = new WeakSet();
      const withEvents = (area, target) => {
        const names = optionalEvents[area] ?? [];
        const handlesPrivacyQuery = isAdGuard && area === "permissions";
        const readsStaticRuleStatus = (isAdGuard || isAdBlock) && area === "declarativeNetRequest";
        const handlesClosedFrames = isAdBlock && area === "webNavigation";
        if ((!names.length && !areas[area] && !handlesPrivacyQuery && !readsStaticRuleStatus && !handlesClosedFrames)
            || !target || typeof target !== "object") return target;
        if (patchedAreas.has(target)) return patchedAreas.get(target);
        patchedAreas.set(target, undefined);
        const stubs = Object.fromEntries(names.filter((name) => target[name] === undefined).map((name) => [name, event()]));
        for (const [name, make] of Object.entries(areas[area] ?? {})) {
          if (target[name] === undefined) stubs[name] = make();
        }
        // WebKit without static rule updates cannot disable individual rules in a ruleset.
        if (isAdGuard && readsStaticRuleStatus && target.getDisabledRuleIds === undefined && target.updateStaticRules === undefined) {
          stubs.getDisabledRuleIds = (_details, callback) => answer([], callback);
        }
        // AdBlock uses this for diagnostics and still lets WebKit enforce its actual quota.
        if (isAdBlock && readsStaticRuleStatus && target.getAvailableStaticRuleCount === undefined) {
          stubs.getAvailableStaticRuleCount = (callback) => answer(undefined, callback);
        }
        if (handlesClosedFrames && typeof target.getAllFrames === "function") {
          const getAllFrames = target.getAllFrames.bind(target);
          stubs.getAllFrames = (details, ...args) => {
            if (args.length) return getAllFrames(details, ...args);
            return (async () => {
              try {
                return await getAllFrames(details);
              } catch (error) {
                if (/Tab not found|Main frame not found/i.test(String(error))) return [];
                throw error;
              }
            })();
          };
        }
        if (isAdGuard && readsStaticRuleStatus && typeof target.updateEnabledRulesets === "function" &&
            typeof target.getEnabledRulesets === "function") {
          stubs.updateEnabledRulesets = adaptAdGuardEnabledRulesets(
            target.updateEnabledRulesets.bind(target), target.getEnabledRulesets.bind(target));
        }
        if (isAdGuard && readsStaticRuleStatus && typeof target.updateDynamicRules === "function" &&
            typeof target.getDynamicRules === "function") {
          const apply = target.updateDynamicRules.bind(target);
          const read = target.getDynamicRules.bind(target);
          stubs.updateDynamicRules = (update, ...args) => {
            const { addRules, removeRuleIds } = update ?? {};
            if (args.length || !Array.isArray(addRules) || !Array.isArray(removeRuleIds) ||
                Object.keys(update).length !== 2 || addRules.length !== removeRuleIds.length ||
                new Set(removeRuleIds).size !== removeRuleIds.length) return apply(update, ...args);
            return (async () => {
              try {
                const current = await read();
                const byID = new Map(current.map(rule => [rule.id, rule]));
                const ids = new Set(removeRuleIds);
                if (current.length === ids.size && new Set(addRules.map(r => r.id)).size === ids.size &&
                    addRules.every(r => ids.has(r.id) && byID.has(r.id) &&
                      ruleKey(r) === ruleKey(byID.get(r.id)))) {
                  globalThis.__athasAdGuardTrace?.("skipped unchanged dynamic rules: " + ids.size);
                  return;
                }
              } catch {}
              return apply(update);
            })();
          };
        }
        if (isAdGuard && readsStaticRuleStatus && typeof target.updateSessionRules === "function") {
          stubs.updateSessionRules = adaptAdGuardSessionRules(target.updateSessionRules.bind(target));
        }
        if (handlesPrivacyQuery && typeof target.contains === "function") {
          const contains = target.contains.bind(target);
          stubs.contains = (details, ...args) =>
            Array.isArray(details?.permissions) && details.permissions.includes("privacy")
              ? answer(false, lastArgument(args)) : contains(details, ...args);
        }
        // Capture native implementations before adding overrides.
        for (const [name, value] of Object.entries(stubs)) setCompatibilityProperty(target, name, value);
        const properties = new Map(Object.entries(stubs));
        if (properties.size) {
          const adapter = new Proxy(target, {
            get(object, name) {
              if (properties.has(name)) return properties.get(name);
              const value = Reflect.get(object, name, object);
              return typeof value === "function" ? value.bind(object) : value;
            },
            has(object, name) { return properties.has(name) || Reflect.has(object, name); },
          });
          patchedAreas.set(target, adapter);
          return adapter;
        }
        if (area === "webRequest") {
          for (const name of ["onBeforeRequest", "onBeforeSendHeaders", "onSendHeaders", "onHeadersReceived",
            "onAuthRequired", "onResponseStarted", "onBeforeRedirect", "onCompleted", "onErrorOccurred"]) {
            const event = target[name];
            if (!event || typeof event.addListener !== "function" || patchedEvents.has(event)) continue;
            patchedEvents.add(event);
            patchWebRequestEvent(event);
          }
        }
      };
      // AdBlock uses idle only for deciding when to present its update page.
      const unavailableIdle = Object.freeze({
        onStateChanged: event(), queryState: (_seconds, callback) => answer("active", callback)
      });
      for (const namespace of namespaces) {
        if (isAdBlock && namespace.idle === undefined) setCompatibilityProperty(namespace, "idle", unavailableIdle);
        const adapters = new Map();
        for (const area of new Set([...Object.keys(areas), ...Object.keys(optionalEvents), "permissions"])) {
          const original = namespace[area];
          const adapted = withEvents(area, original);
          if (adapted) {
            setCompatibilityProperty(namespace, area, adapted);
            adapters.set(area, adapted);
          }
        }
        if (isAdGuard && namespace === globalThis.chrome) {
          // AdGuard uses chrome.* for its request rules and privacy checks.
          // Keep browser.runtime and its native events available to WebKit.
          setCompatibilityProperty(globalThis, "chrome", new Proxy(namespace, {
            get(object, name) { return adapters.get(name) ?? Reflect.get(object, name, object); },
          }));
        }
      }
      globalThis[installed] = true;
    })();
    """#

    enum PatchError: LocalizedError {
        case missingManifest

        var errorDescription: String? {
            String(localized: "The extension has no manifest.json.")
        }
    }

    // WebKit accepts response header edits in an action but ignores header predicates
    // in a condition. Keeping the rest of such a rule would broaden its scope.
    static func filteredRuleSets(in directory: URL, write: (String, Data) throws -> Void) throws {
        let manifest = try Data(contentsOf: directory.appending(path: "manifest.json"))
        let object = try JSONSerialization.jsonObject(with: manifest, options: .json5Allowed) as? [String: Any]
        guard let dnr = object?["declarative_net_request"] as? [String: Any],
              let resources = dnr["rule_resources"] as? [[String: Any]] else { return }

        let root = directory.resolvingSymlinksInPath()
        let keys = ["responseHeaders", "excludedResponseHeaders"]
        let markers = keys.map { Data(("\"" + $0 + "\"").utf8) }

        for path in Set(resources.compactMap({ $0["path"] as? String })) {
            guard !path.split(separator: "/").contains("..") else { continue }
            let file = root.appending(path: path)
            guard file.resolvingSymlinksInPath().path == file.path,
                  file.path.hasPrefix(root.path + "/") else { continue }

            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            guard markers.contains(where: { data.range(of: $0) != nil }),
                  let rules = try JSONSerialization.jsonObject(with: data, options: .json5Allowed) as? [[String: Any]]
            else { continue }

            let supported = rules.filter { rule in
                guard let condition = rule["condition"] as? [String: Any] else { return true }
                return !keys.contains { condition[$0] != nil }
            }
            if supported.count != rules.count {
                try write(path, JSONSerialization.data(withJSONObject: supported, options: .withoutEscapingSlashes))
            }
        }
    }

    /// Adds the compatibility script to an unpacked extension: before its background script, and at the top of every
    /// page it has. Patching twice changes nothing.
    static func patch(directory: URL, extensionID: String, fileManager: FileManager = .default) throws {
        let manifestURL = directory.appending(path: "manifest.json")
        guard let data = fileManager.contents(atPath: manifestURL.path),
              var manifest = try JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [String: Any]
        else { throw PatchError.missingManifest }
        let scriptURL = directory.appending(path: scriptName)
        let webKit = Bundle(identifier: "com.apple.WebKit")?.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let version = manifest["version"] as? String ?? ""
        let versions = [ProcessInfo.processInfo.operatingSystemVersionString, webKit ?? "", version]
        let build = Data(versions.joined(separator: "-").utf8).base64EncodedString()
        var source = script.replacingOccurrences(of: "__ATHAS_WEBKIT_BUILD__", with: build)
        #if DEBUG
        source += #"""

        (() => {
          const runtime = globalThis.browser?.runtime;
          if (runtime?.id === "bgnkhhnnamicmpeenaelnjfhikgbkllg") {
            globalThis.__athasAdGuardTrace = phase =>
              console.error("Athas AdGuard timing: " + phase + " at " + Math.round(performance.now()) + " ms");
          }
          if (typeof ServiceWorkerGlobalScope === "undefined" || !(self instanceof ServiceWorkerGlobalScope)) return;
          if (!["gighmmpiobklfepjocnamgkkbiglidom", "bgnkhhnnamicmpeenaelnjfhikgbkllg"].includes(runtime?.id)) return;
          if (runtime.id === "bgnkhhnnamicmpeenaelnjfhikgbkllg") {
            globalThis.__athasAdGuardTrace("worker script entered");
            self.addEventListener("initialized", () => globalThis.__athasAdGuardTrace("vendor initialization complete"), { once: true });
            self.addEventListener("unhandledrejection", event => {
              const cause = event.reason?.cause ?? event.reason;
              console.error("AdGuard startup rejection: " + String(cause?.message ?? cause));
            });
          }
          runtime.onMessage.addListener((message, sender, reply) => {
            if (message?.athasDiagnostic === "backgroundPing" && sender.url?.startsWith(runtime.getURL(""))) {
              reply("pong");
            }
          });
        })();
        """#
        #endif
        let scriptData = Data(source.utf8)
        if fileManager.contents(atPath: scriptURL.path) != scriptData {
            try scriptData.write(to: scriptURL, options: .atomic)
        }

        var manifestChanged = false
        if var background = manifest["background"] as? [String: Any] {
            if let worker = background["service_worker"] as? String, worker != backgroundWrapperName {
                let isModule = background["type"] as? String == "module"
                let path = "/" + worker.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let wrapper = isModule ? "import \"/\(scriptName)\";\nimport \"\(path)\";\n"
                                       : "importScripts(\"/\(scriptName)\", \"\(path)\");\n"
                try Data(wrapper.utf8).write(to: directory.appending(path: backgroundWrapperName), options: .atomic)
                background["service_worker"] = backgroundWrapperName
                manifestChanged = true
            }
            if let scripts = background["scripts"] as? [String], scripts.first != scriptName {
                background["scripts"] = [scriptName] + scripts
                manifestChanged = true
            }
            // Remove the exact event-page configuration used by the compatibility
            // experiment, restoring the vendor's service worker for existing installs.
            let eventPageScripts = [
                "gighmmpiobklfepjocnamgkkbiglidom": "abp-background.js",
                "bgnkhhnnamicmpeenaelnjfhikgbkllg": "pages/background.js",
            ]
            if let entry = eventPageScripts[extensionID],
               let wrapper = try? String(contentsOf: directory.appending(path: backgroundWrapperName), encoding: .utf8),
               wrapper == "importScripts(\"/\(scriptName)\", \"/\(entry)\");\n" {
                if background["scripts"] as? [String] == [scriptName, entry],
                   background["preferred_environment"] as? String == "document" {
                    background.removeValue(forKey: "scripts")
                    background.removeValue(forKey: "preferred_environment")
                    manifestChanged = true
                }
            }
            manifest["background"] = background
        }

        if var contentScripts = manifest["content_scripts"] as? [[String: Any]] {
            for index in contentScripts.indices {
                guard var scripts = contentScripts[index]["js"] as? [String], scripts.first != scriptName,
                      contentScripts[index]["world"] as? String != "MAIN" else { continue }
                scripts.insert(scriptName, at: 0)
                contentScripts[index]["js"] = scripts
                manifestChanged = true
            }
            manifest["content_scripts"] = contentScripts
        }
        if manifestChanged {
            let output = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .withoutEscapingSlashes])
            try output.write(to: manifestURL, options: .atomic)
        }

        let pages = fileManager.enumerator(at: directory, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { ["html", "htm"].contains($0.pathExtension.lowercased()) } ?? []
        for page in pages {
            try addScript(to: page)
        }
        if extensionID == "bgnkhhnnamicmpeenaelnjfhikgbkllg",
           (manifest["action"] as? [String: Any])?["default_popup"] as? String == "pages/popup.html" {
            try deferAdGuardPopup(in: directory)
            #if DEBUG
            try traceAdGuardRuleStages(in: directory)
            #endif
        }
    }

    #if DEBUG
    private static func traceAdGuardRuleStages(in directory: URL) throws {
        let wrapper = directory.appending(path: backgroundWrapperName)
        let normal = "importScripts(\"/\(scriptName)\", \"/pages/background.js\");\n"
        let path = "pages/__athas_adguard_rule_trace.js"
        let instrumented = "importScripts(\"/\(scriptName)\", \"/\(path)\");\n"
        guard let current = try? String(contentsOf: wrapper, encoding: .utf8),
              current == normal || current == instrumented else { return }
        guard ProcessInfo.processInfo.arguments.contains("--athas-trace-adguard-rules") else {
            if current == instrumented { try normal.write(to: wrapper, atomically: true, encoding: .utf8) }
            return
        }
        var source = try String(contentsOf: directory.appending(path: "pages/background.js"), encoding: .utf8)
        let spans: [(String, String)] = [
            ("engine_engine.start()", "engine startup"),
            ("FiltersApi.updateFiltering(filtersIdsToDisable, filtersIdsToEnable)", "static filter selection"),
            ("TsWebExtension.loadStaticRulesets(configuration.rulesetsPath, staticFilters, enabledRulesetsIds)", "read static rulesets"),
            ("DynamicRulesApi.prepareDynamicFiltering(allowlistFilter, blockingPageTrustedFilter, userRulesFilter, customFilters, enabledStaticRulesets, this.webAccessibleResourcesPath)", "convert dynamic filters"),
            ("DynamicRulesApi.applyDynamicFiltering(res.dynamicRules, enabledStaticRulesets, limitedDynamicCspRules.rules, cspRules.ruleset)", "dynamic rule preparation and application"),
            ("index_mv3_engineApi.waitingForEngine;", "cosmetic engine"),
        ]
        for (expression, label) in spans {
            let plain = "await " + expression.trimmingCharacters(in: CharacterSet(charactersIn: ";"))
            source = source.replacingOccurrences(of: plain, with: """
            await (async () => {
                globalThis.__athasAdGuardTrace?.('begin \(label)');
                try { return await \(expression.trimmingCharacters(in: CharacterSet(charactersIn: ";"))); }
                finally { globalThis.__athasAdGuardTrace?.('end \(label)'); }
            })()
            """)
        }
        let begin = "const cspRules = await CspRulesManager.build(enabledStaticFilters,"
        source = source.replacingOccurrences(of: begin, with: """
        globalThis.__athasAdGuardTrace?.('begin rebuild CSP filters');
        \(begin)
        """).replacingOccurrences(of: "res.cspRules = { errors: cspRules.staticErrors };", with: """
        globalThis.__athasAdGuardTrace?.('end rebuild CSP filters');
        res.cspRules = { errors: cspRules.staticErrors };
        """)
        let update = "await browser_polyfill.declarativeNetRequest.updateDynamicRules({\n            removeRuleIds: existingRules.map((rule) => rule.id),"
        source = source.replacingOccurrences(of: update, with: """
        const athasCanonical = value => JSON.stringify(value, (_, child) =>
            child && typeof child === 'object' && !Array.isArray(child)
              ? Object.fromEntries(Object.keys(child).sort().map(key => [key, child[key]])) : child);
        const athasOrdered = value => [...value].sort((left, right) => left.id - right.id);
        const athasSame = athasCanonical(athasOrdered(existingRules)) === athasCanonical(athasOrdered(rules));
        globalThis.__athasAdGuardTrace?.('dynamic update old=' + existingRules.length + ' new=' + rules.length + ' identical=' + athasSame);
        \(update)
        """)
        try source.write(to: directory.appending(path: path), atomically: true, encoding: .utf8)
        try instrumented.write(to: wrapper, atomically: true, encoding: .utf8)
    }
    #endif

    /// AdGuard creates its message handlers asynchronously. Its popup assumes those
    /// handlers can already answer and can leave the first open blank if they cannot.
    private static func deferAdGuardPopup(in directory: URL) throws {
        let page = directory.appending(path: "pages/popup.html")
        var html = try String(contentsOf: page, encoding: .utf8)
        let bootstrap = "__athas_adguard_popup.js"
        let tag = "<script src=\"/\(bootstrap)\"></script>"
        let vendorScripts = ["../pages/popup.js", "../runtime.js", "../vendors/react.js", "../vendors/mobx.js"]
            .map { "<script src=\"\($0)\"></script>" }.joined()

        if let range = html.range(of: vendorScripts), html.range(of: vendorScripts, options: [], range: range.upperBound..<html.endIndex) == nil {
            html.replaceSubrange(range, with: tag)
            try adGuardPopupBootstrap.write(to: directory.appending(path: bootstrap), atomically: true, encoding: .utf8)
            try html.write(to: page, atomically: true, encoding: .utf8)
        } else if html.contains(tag) {
            let script = directory.appending(path: bootstrap)
            if (try? String(contentsOf: script, encoding: .utf8)) != adGuardPopupBootstrap {
                try adGuardPopupBootstrap.write(to: script, atomically: true, encoding: .utf8)
            }
        }
    }

    private static let adGuardPopupBootstrap = #"""
    (() => {
      const root = document.getElementById("root");
      const runtime = globalThis.browser?.runtime;
      if (!root || runtime?.id !== "bgnkhhnnamicmpeenaelnjfhikgbkllg") return;

      const status = document.createElement("p");
      status.setAttribute("role", "status");
      status.textContent = "Starting AdGuard…";
      root.append(status);
      globalThis.__athasAdGuardTrace?.("popup requested");

      const delay = (ms, value) => new Promise(resolve => setTimeout(resolve, ms, value));
      const ready = async () => {
        const message = { handlerName: "app", type: "getIsAppInitialized" };
        const deadline = performance.now() + 60000;
        while (performance.now() < deadline) {
          try {
            if (await Promise.race([runtime.sendMessage(message), delay(1500, false)]) === true) return true;
          } catch {}
          await delay(250);
        }
        return false;
      };
      const loadScript = (path) => new Promise((resolve, reject) => {
        const script = document.createElement("script");
        script.src = path;
        script.onload = resolve;
        script.onerror = reject;
        document.body.append(script);
      });

      (async () => {
        try {
          if (!await ready()) throw new Error("AdGuard background is not ready");
          globalThis.__athasAdGuardTrace?.("popup received background readiness");
          if (globalThis.__athasAdGuardTrace) {
            const observer = new MutationObserver(() => {
              if (!root.querySelector("button.popup-header__button[title]")) return;
              observer.disconnect();
              globalThis.__athasAdGuardTrace("popup controls rendered");
            });
            observer.observe(root, { childList: true, subtree: true });
          }
          for (const script of ["../pages/popup.js", "../runtime.js", "../vendors/react.js", "../vendors/mobx.js"]) {
            await loadScript(script);
          }
          status.remove();
        } catch {
          status.textContent = "AdGuard could not finish starting.";
          const retry = document.createElement("button");
          retry.textContent = "Retry";
          retry.addEventListener("click", () => location.reload());
          root.append(retry);
        }
      })();
    })();
    """#

    private static func addScript(to page: URL) throws {
        guard var html = try? String(contentsOf: page, encoding: .utf8) else { return }
        let tag = "<script src=\"/\(scriptName)\"></script>"
        guard !html.contains(tag) else { return }

        if let head = html.range(of: "<head[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            html.insert(contentsOf: tag, at: head.upperBound)
        } else if let doctype = html.range(of: "<!doctype[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            html.insert(contentsOf: tag, at: doctype.upperBound)
        } else {
            html = tag + html
        }
        try html.write(to: page, atomically: true, encoding: .utf8)
    }

    /// Unpacks a ZIP archive into a folder, so the extension's files can be patched.
    static func unzip(_ archive: URL, to destination: URL) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, destination.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }

    /// Identify the WebKit host to extension code that selects its Safari adapter.
    static var applicationNameForUserAgent: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "Version/\(version.majorVersion).\(version.minorVersion) Safari/605.1.15"
    }
}

/// Only the bundled filter resources are immutable. Keep compiled rules, databases and user filters
/// under WebKit's control. Serialize jobs so profiles never stage several large copies at once.
actor ExtensionRuleStorage {
    static let shared = ExtensionRuleStorage()

    static func directory(in package: URL, storeID: String) -> URL? {
        switch storeID {
            case "bgnkhhnnamicmpeenaelnjfhikgbkllg": package.appending(path: "filters")
            case "gighmmpiobklfepjocnamgkkbiglidom": package.appending(path: "data/rules")
            default: nil
        }
    }

    /// WebKit writes an all-FF header to ContentRuleListXXXXXX, then finalizes and renames it.
    /// Only discard incomplete, unopened files superseded by a newer compiled list.
    func removeAbandonedCompilations(in directory: URL) {
        let compiled = directory.appending(path: "DeclarativeNetRequestContentRuleList.data")
        var current = stat()
        guard directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path,
              lstat(compiled.path, &current) == 0, current.st_mode & S_IFMT == S_IFREG, current.st_size > 32,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let cutoff = min(time(nil) - 24 * 60 * 60, current.st_mtimespec.tv_sec)

        for name in names where name.wholeMatch(of: /ContentRuleList[A-Za-z0-9]{6}/) != nil {
            let path = directory.appending(component: name).path
            var info = stat(), latest = stat()
            var pid: pid_t = 0
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_uid == getuid(), info.st_mtimespec.tv_sec < cutoff,
                  hasIncompleteHeader(path),
                  proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, path, 0, &pid, Int32(MemoryLayout<pid_t>.size)) == 0,
                  lstat(path, &latest) == 0, latest.st_ino == info.st_ino, latest.st_size == info.st_size,
                  latest.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec else { continue }
            unlink(path)
        }
    }

    private func hasIncompleteHeader(_ path: String) -> Bool {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var bytes = [UInt8](repeating: 0, count: 32)
        let count = read(fd, &bytes, 32)
        return count == 0 || (count == 32 && bytes.allSatisfy { $0 == 0xff })
    }

    /// Let macOS compress regular files transparently. A failed copy or unsupported filesystem
    /// must leave the installed package usable. Never decompress and rewrite files at startup.
    func compress(in directory: URL) -> Bool {
        let manager = FileManager.default
        guard directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path,
              let available = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              available > 512 * 1024 * 1024,
              let staging = try? manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                             appropriateFor: directory, create: true) else { return false }
        defer {
            try? manager.removeItem(at: staging)
        }

        let copy = Process()
        copy.executableURL = URL(filePath: "/usr/bin/ditto")
        copy.arguments = ["--noclone", "--hfsCompression", directory.path, staging.path]

        do {
            try copy.run()
        } catch {
            return false
        }

        copy.waitUntilExit()
        guard copy.terminationStatus == 0, let files = manager.enumerator(atPath: directory.path) else { return false }

        for case let path as String in files {
            let original = directory.appending(path: path).path
            let candidate = staging.appending(path: path).path
            var before = stat(), after = stat(), latest = stat()

            guard lstat(original, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
                  lstat(candidate, &after) == 0, after.st_mode & S_IFMT == S_IFREG,
                  after.st_blocks < before.st_blocks, before.st_size == after.st_size,
                  manager.contentsEqual(atPath: original, andPath: candidate),
                  lstat(original, &latest) == 0, latest.st_ino == before.st_ino else { continue }
            // Both paths are on the same volume. Atomically publish only smaller, byte-identical files.
            guard rename(candidate, original) == 0 else { return false }
        }
        return true
    }
}

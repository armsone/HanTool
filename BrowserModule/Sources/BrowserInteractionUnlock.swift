import Foundation
import WebKit
import Combine

public enum InteractionUnlockMode: String, Codable, CaseIterable, Identifiable {
    case auto = "auto"
    case force = "force"
    case off = "off"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "자동 해제 (기본)"
        case .force: return "강제 해제"
        case .off: return "사용 안 함"
        }
    }

    public var shortLabel: String {
        switch self {
        case .auto: return "자동"
        case .force: return "강제"
        case .off: return "끔"
        }
    }

    public var symbolName: String {
        switch self {
        case .auto: return "cursorarrow.click.2"
        case .force: return "lock.open.fill"
        case .off: return "hand.raised.slash"
        }
    }
}

@MainActor
public final class BrowserInteractionUnlock: ObservableObject {
    public static let shared = BrowserInteractionUnlock()

    private static let globalModeKey = "browserInteractionUnlockGlobalMode"
    private static let siteExceptionsKey = "browserInteractionUnlockSiteExceptions"

    @Published public private(set) var globalMode: InteractionUnlockMode
    @Published public private(set) var siteExceptions: [String: InteractionUnlockMode]

    private init() {
        let defaults = HTDBrowserDefaults.standard
        if let raw = defaults.string(forKey: Self.globalModeKey),
           let mode = InteractionUnlockMode(rawValue: raw) {
            self.globalMode = mode
        } else {
            self.globalMode = .auto
        }

        if let rawDict = defaults.dictionary(forKey: Self.siteExceptionsKey) as? [String: String] {
            var parsed: [String: InteractionUnlockMode] = [:]
            for (host, rawMode) in rawDict {
                if let mode = InteractionUnlockMode(rawValue: rawMode) {
                    parsed[host] = mode
                }
            }
            self.siteExceptions = parsed
        } else {
            self.siteExceptions = [:]
        }
    }

    public static func canonicalHost(for url: URL?) -> String? {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else {
            return nil
        }
        return host
    }

    public func siteException(for url: URL?) -> InteractionUnlockMode? {
        guard let host = Self.canonicalHost(for: url) else { return nil }
        return siteExceptions[host]
    }

    public func effectiveMode(for url: URL?) -> InteractionUnlockMode {
        siteException(for: url) ?? globalMode
    }

    public func setGlobalMode(_ mode: InteractionUnlockMode) {
        guard globalMode != mode else { return }
        globalMode = mode
        HTDBrowserDefaults.standard.set(mode.rawValue, forKey: Self.globalModeKey)
    }

    public func setSiteMode(_ mode: InteractionUnlockMode?, for url: URL?) {
        guard let host = Self.canonicalHost(for: url) else { return }
        if let mode {
            siteExceptions[host] = mode
        } else {
            siteExceptions.removeValue(forKey: host)
        }
        let rawDict = siteExceptions.mapValues(\.rawValue)
        HTDBrowserDefaults.standard.set(rawDict, forKey: Self.siteExceptionsKey)
    }

    public func apply(to webView: WKWebView?, url: URL?) {
        guard let webView else { return }
        let mode = effectiveMode(for: url ?? webView.url)
        let js = Self.injectionScript(for: mode)
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func applyToAllTabs(_ tabs: [LoginBrowserModel]) {
        for tab in tabs {
            guard !tab.isShowingHome, let wv = tab.webView else { continue }
            apply(to: wv, url: wv.url ?? tab.currentURL)
        }
    }

    public static func injectionScript(for mode: InteractionUnlockMode) -> String {
        let modeLiteral = mode.rawValue
        return """
        (function() {
          var MODE = '\(modeLiteral)';
          var STYLE_ID = '__htd-interaction-unlock-style';
          var PRESERVED_SELECTOR = 'input, textarea, select, option, button, a, video, audio, canvas, [contenteditable=""], [contenteditable="true"], [contenteditable="plaintext-only"], [draggable="true"], [role="button"], [role="textbox"], [role="menu"], [role="menuitem"], [role="dialog"], [role="application"], [role="slider"], .CodeMirror, .monaco-editor, .ProseMirror, .ql-editor, .mapboxgl-map, .leaflet-container, .gm-style';

          function isPreservedTarget(target) {
            if (!target || !target.closest) return true;
            return !!target.closest(PRESERVED_SELECTOR);
          }

          function isSimpleBlockerBody(body) {
            var s = body
              .replace(/\\/\\*[\\s\\S]*?\\*\\//g, '')
              .replace(/\\/\\/[^\\n\\r]*/g, '')
              .trim();
            if (!s) return false;
            if (/^return\\s+false\\s*;?$/.test(s)) return true;
            if (/^(?:[a-zA-Z_$][\\w$]*\\s*\\.\\s*preventDefault\\s*\\(\\s*\\)\\s*;?\\s*)+$/.test(s)) return true;
            if (/^(?:[a-zA-Z_$][\\w$]*\\s*\\.\\s*preventDefault\\s*\\(\\s*\\)\\s*;?\\s*)+return\\s+false\\s*;?$/.test(s)) return true;
            if (/^return\\s+[a-zA-Z_$][\\w$]*\\s*\\.\\s*preventDefault\\s*\\(\\s*\\)\\s*(?:,\\s*false)?\\s*;?$/.test(s)) return true;
            return false;
          }

          function isSimpleBlockerFunction(fn) {
            if (typeof fn !== 'function') return false;
            var src;
            try {
              src = Function.prototype.toString.call(fn).trim();
            } catch (e) {
              return false;
            }
            var braceIdx = src.indexOf('{');
            if (braceIdx !== -1) {
              var lastBrace = src.lastIndexOf('}');
              if (lastBrace <= braceIdx) return false;
              return isSimpleBlockerBody(src.slice(braceIdx + 1, lastBrace));
            }
            var arrowIdx = src.indexOf('=>');
            if (arrowIdx !== -1) {
              var expr = src.slice(arrowIdx + 2).trim();
              if (expr === 'false') return true;
              if (/^[a-zA-Z_$][\\w$]*\\s*\\.\\s*preventDefault\\s*\\(\\s*\\)$/.test(expr)) return true;
            }
            return false;
          }

          function bypassSimpleBlockersForEvent(win, doc, e) {
            var prop = 'on' + e.type;
            var chain = [];
            var cur = e.target;
            while (cur) {
              chain.push(cur);
              cur = cur.parentNode;
            }
            if (chain.indexOf(doc) === -1) chain.push(doc);
            if (chain.indexOf(win) === -1) chain.push(win);

            var restores = [];
            for (var i = 0; i < chain.length; i++) {
              var node = chain[i];
              if (!node) continue;
              var fn = node[prop];
              if (isSimpleBlockerFunction(fn)) {
                restores.push({ node: node, prop: prop, fn: fn });
                node[prop] = null;
              }
            }
            if (restores.length > 0) {
              win.setTimeout(function() {
                for (var k = 0; k < restores.length; k++) {
                  var r = restores[k];
                  if (r.node[r.prop] === null) {
                    r.node[r.prop] = r.fn;
                  }
                }
              }, 0);
            }
          }

          function buildAutoCSS() {
            var contentSelectors = 'p, article, section, main, blockquote, pre, code, h1, h2, h3, h4, h5, h6, li, td, th';
            var parts = contentSelectors + ', :is(' + contentSelectors + ') span';
            var targetSelector = ':is(' + parts + '):not(:is(' + PRESERVED_SELECTOR + '), :is(' + PRESERVED_SELECTOR + ') *)';
            return (
              targetSelector + ' {' +
              ' -webkit-user-select: text !important; user-select: text !important;' +
              '}'
            );
          }

          function applyToWindow(win, mode) {
            if (!win) return;
            var doc;
            try {
              doc = win.document;
              if (!doc) return;
            } catch (e) {
              return;
            }

            var state = win.__htdInteractionUnlock;
            if (!state) {
              state = { mode: 'off', listeners: [], observer: null, iframeLoadHandlers: [] };
              win.__htdInteractionUnlock = state;
            }

            if (state.listeners) {
              for (var i = 0; i < state.listeners.length; i++) {
                var item = state.listeners[i];
                win.removeEventListener(item.type, item.fn, true);
              }
              state.listeners = [];
            }

            var existingStyle = doc.getElementById(STYLE_ID);
            if (existingStyle && existingStyle.parentNode) {
              existingStyle.parentNode.removeChild(existingStyle);
            }

            if (state.observer) {
              state.observer.disconnect();
              state.observer = null;
            }

            if (mode === 'off') {
              if (state.iframeLoadHandlers) {
                for (var h = 0; h < state.iframeLoadHandlers.length; h++) {
                  var entry = state.iframeLoadHandlers[h];
                  entry.iframe.removeEventListener('load', entry.fn);
                }
                state.iframeLoadHandlers = [];
              }
              state.mode = 'off';
              var offFrames = doc.querySelectorAll('iframe');
              for (var f = 0; f < offFrames.length; f++) {
                try { applyToWindow(offFrames[f].contentWindow, 'off'); } catch (e) {}
              }
              return;
            }

            state.mode = mode;

            function pruneIframeLoadHandlers() {
              if (!state.iframeLoadHandlers || state.iframeLoadHandlers.length === 0) return;
              var kept = [];
              for (var idx = 0; idx < state.iframeLoadHandlers.length; idx++) {
                var entry = state.iframeLoadHandlers[idx];
                if (entry.iframe && entry.iframe.isConnected) {
                  kept.push(entry);
                } else if (entry.iframe) {
                  entry.iframe.removeEventListener('load', entry.fn);
                }
              }
              state.iframeLoadHandlers = kept;
            }

            pruneIframeLoadHandlers();

            function injectStyle(cssText) {
              var style = doc.createElement('style');
              style.id = STYLE_ID;
              style.textContent = cssText;
              (doc.head || doc.documentElement).appendChild(style);
            }

            function attachToIframe(iframe) {
              if (!iframe || iframe.tagName !== 'IFRAME') return;
              pruneIframeLoadHandlers();
              var alreadyTracked = false;
              for (var idx = 0; idx < state.iframeLoadHandlers.length; idx++) {
                if (state.iframeLoadHandlers[idx].iframe === iframe) {
                  alreadyTracked = true;
                  break;
                }
              }
              if (!alreadyTracked) {
                var onLoad = function() {
                  if (state.mode === 'off') return;
                  try { applyToWindow(iframe.contentWindow, state.mode); } catch (e) {}
                };
                iframe.addEventListener('load', onLoad);
                state.iframeLoadHandlers.push({ iframe: iframe, fn: onLoad });
              }
              try {
                if (iframe.contentWindow && iframe.contentDocument && iframe.contentDocument.readyState !== 'loading') {
                  applyToWindow(iframe.contentWindow, state.mode);
                }
              } catch (e) {}
            }

            if (mode === 'auto') {
              injectStyle(buildAutoCSS());
              var autoEvents = ['contextmenu', 'selectstart', 'copy', 'mousedown'];
              for (var i = 0; i < autoEvents.length; i++) {
                (function(evType) {
                  var fn = function(e) {
                    if (isPreservedTarget(e.target)) return;
                    bypassSimpleBlockersForEvent(win, doc, e);
                  };
                  win.addEventListener(evType, fn, true);
                  state.listeners.push({ type: evType, fn: fn });
                })(autoEvents[i]);
              }
            } else if (mode === 'force') {
              injectStyle('* { -webkit-user-select: text !important; user-select: text !important; }');
              var forceEvents = ['contextmenu', 'selectstart', 'copy'];
              for (var j = 0; j < forceEvents.length; j++) {
                (function(evType) {
                  var fn = function(e) {
                    e.stopImmediatePropagation();
                  };
                  win.addEventListener(evType, fn, true);
                  state.listeners.push({ type: evType, fn: fn });
                })(forceEvents[j]);
              }
            }

            var frames = doc.querySelectorAll('iframe');
            for (var f = 0; f < frames.length; f++) {
              attachToIframe(frames[f]);
            }

            if (typeof win.MutationObserver === 'function' && (doc.documentElement || doc)) {
              var observer = new win.MutationObserver(function(mutations) {
                if (state.mode === 'off') return;
                var hasRemoved = false;
                for (var m = 0; m < mutations.length; m++) {
                  if (mutations[m].removedNodes && mutations[m].removedNodes.length > 0) {
                    hasRemoved = true;
                  }
                  var added = mutations[m].addedNodes;
                  for (var n = 0; n < added.length; n++) {
                    var node = added[n];
                    if (!node || node.nodeType !== 1) continue;
                    if (node.tagName === 'IFRAME') {
                      attachToIframe(node);
                    } else if (node.querySelectorAll) {
                      var nested = node.querySelectorAll('iframe');
                      for (var k = 0; k < nested.length; k++) {
                        attachToIframe(nested[k]);
                      }
                    }
                  }
                }
                if (hasRemoved) {
                  pruneIframeLoadHandlers();
                }
              });
              observer.observe(doc.documentElement || doc, { childList: true, subtree: true });
              state.observer = observer;
            }
          }

          applyToWindow(window, MODE);
        })();
        """
    }
}

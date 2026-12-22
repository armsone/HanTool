import WebKit

/// Resolves which YouTube video a click/drag meant: the nearest clicked link, else the nearest card around the
/// pointer (shadow roots and composed paths included). Only youtube.com / *.youtube.com / youtu.be video addresses
/// (watch?v=, /shorts/ID, /live/ID, youtu.be/ID) count; thumbnails (i.ytimg.com) are never a video, and a card that
/// holds several different videos resolves to nothing instead of an unrelated one. Pure page reading, no clicks.
enum YouTubeLink {
    static let dragWorld = WKContentWorld.world(name: "HttpsDownYouTubeDrag")

    /// JS function definitions (`htdYTPoint(x, y)` for a context-menu position, `htdYTNode(node)` for a drag target).
    /// Both return a canonical video address or null.
    static let functions = #"""
    var htdYTHost = /(?:^|\.)youtube\.com$|^youtu\.be$/i;
    var htdYTCard = /^(?:yt-lockup-view-model|ytd-thumbnail|ytd-video-preview|ytd-[a-z-]*(?:renderer|lockup)[a-z-]*|ytm-[a-z-]*(?:renderer|lockup)[a-z-]*)$/;
    function htdYTVideo(raw, base) {
      try {
        var u = new URL(raw, base), h = u.hostname.toLowerCase(), id = null, kind = 'watch', m;
        if (u.protocol !== 'https:' && u.protocol !== 'http:') return null;
        if (h === 'youtu.be') { m = u.pathname.match(/^\/([A-Za-z0-9_-]{11})\/?$/); id = m && m[1]; }
        else if (htdYTHost.test(h)) {
          if (u.pathname === '/watch') id = u.searchParams.get('v');
          else { m = u.pathname.match(/^\/(shorts|live)\/([A-Za-z0-9_-]{11})\/?$/); if (m) { kind = m[1]; id = m[2]; } }
        }
        if (!id || !/^[A-Za-z0-9_-]{11}$/.test(id)) return null;
        return kind === 'watch' ? 'https://www.youtube.com/watch?v=' + id : 'https://www.youtube.com/' + kind + '/' + id;
      } catch (e) { return null; }
    }
    function htdYTNode(start) {
      var node = start;
      for (var depth = 0; node && depth < 40; depth++) {
        if (node.nodeType === 1) {
          if (node.tagName === 'A' && node.getAttribute('href') !== null) {
            var own = htdYTVideo(node.href || node.getAttribute('href'), node.baseURI);
            if (own) return own;
            var nonVideo = false; try { var pu = new URL(node.href || node.getAttribute('href'), node.baseURI); nonVideo = pu.protocol === 'https:' || pu.protocol === 'http:'; } catch (e) {}
            if (nonVideo) return null;
          }
          if (htdYTCard.test(node.tagName.toLowerCase())) {
            var seen = {}, count = 0, found = null;
            var roots = [node]; if (node.shadowRoot) roots.push(node.shadowRoot);
            for (var r = 0; r < roots.length; r++) {
              var links = roots[r].querySelectorAll('a[href]');
              for (var i = 0; i < links.length && i < 60; i++) {
                var v = htdYTVideo(links[i].href || links[i].getAttribute('href'), links[i].baseURI);
                if (v && !seen[v]) { seen[v] = 1; count++; found = v; }
              }
            }
            if (count === 1) return found;
            if (count > 1) return null;
          }
        }
        node = node.assignedSlot || node.parentNode || (node.host || null);
      }
      return null;
    }
    function htdYTPoint(x, y) {
      var el = document.elementFromPoint(x, y);
      for (var i = 0; i < 8 && el && el.shadowRoot; i++) {
        var inner = el.shadowRoot.elementFromPoint(x, y);
        if (!inner || inner === el) break;
        el = inner;
      }
      return htdYTNode(el);
    }
    """#

    /// Top-frame user script: gives a drag that starts on a video card/thumbnail a URL payload (the existing download
    /// drop target reads it). The page's own drag behaviour is untouched; nothing is queued by the drag itself.
    static var dragScript: WKUserScript {
        let source = "(function () { try { if (window !== window.top || !/(?:^|\\.)youtube\\.com$/i.test(location.hostname)) return;\n"
            + functions
            + #"""
            window.addEventListener('dragstart', function (e) {
              try {
                if (!e.isTrusted || !e.dataTransfer) return;
                var path = e.composedPath ? e.composedPath() : [e.target];
                var url = htdYTNode(path[0]);
                if (!url) return;
                e.dataTransfer.setData('text/uri-list', url);
                e.dataTransfer.setData('text/plain', url);
                // The page's own later dragstart handlers must not cancel the drag (no preventDefault here).
                e.stopImmediatePropagation();
              } catch (err) {}
            }, true);
            var marked = [];
            function restore() {
              while (marked.length) {
                var m = marked.pop();
                if (m.previous === null) m.node.removeAttribute('draggable'); else m.node.setAttribute('draggable', m.previous);
              }
            }
            function mark(n) {
              if (!n || n.nodeType !== 1) return;
              for (var i = 0; i < marked.length; i++) if (marked[i].node === n) return;
              marked.push({ node: n, previous: n.getAttribute('draggable') });
              n.setAttribute('draggable', 'true');
            }
            window.addEventListener('pointerdown', function (e) {
              try {
                restore();
                if (e.button !== 0 || !e.isTrusted) return;
                var path = e.composedPath ? e.composedPath() : [e.target], target = null;
                for (var i = 0; i < path.length && i < 40; i++) {
                  var n = path[i];
                  if (!n || n.nodeType !== 1) continue;
                  if (/^(?:input|textarea|select|button|option|label|form)$/i.test(n.tagName) || n.isContentEditable) return;
                  if (n.tagName === 'A' && n.getAttribute('href') !== null) {
                    if (!htdYTVideo(n.href || n.getAttribute('href'), n.baseURI)) return;
                    target = n; break;
                  }
                  if (!target && htdYTCard.test(n.tagName.toLowerCase())) target = n;
                }
                if (!target || !htdYTNode(path[0])) return;
                // Native image drag starts from the actual pointer target (often the thumbnail image), so mark it too.
                mark(path[0]);
                mark(target);
              } catch (err) {}
            }, true);
            window.addEventListener('pointerup', restore, true);
            window.addEventListener('dragend', restore, true);
            } catch (e) {} })();
            """#
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: dragWorld)
    }

    static let captionsWorld = WKContentWorld.world(name: "HttpsDownYouTubeCaptions")

    /// All-frames user script for YouTube / youtube-nocookie: keeps player captions/subtitles disabled
    /// without touching account settings or storage, prevents caption flicker, and avoids DOM/click loops.
    static var disableCaptionsScript: WKUserScript {
        let source = #"""
        (function () {
          try {
            if (!/^(?:(?:[a-z0-9-]+\.)*youtube\.com|(?:[a-z0-9-]+\.)*youtube-nocookie\.com)$/i.test(location.hostname)) return;
            if (window.__htdYTCaptionsDisabled) return;
            window.__htdYTCaptionsDisabled = true;

            var styleId = 'htd-yt-no-captions-style';
            function ensureStyle() {
              if (document.getElementById(styleId)) return;
              var parent = document.head || document.documentElement;
              if (!parent) return;
              var style = document.createElement('style');
              style.id = styleId;
              style.textContent = '.ytp-caption-window-container,.caption-window,.ytp-caption-segment{display:none!important;opacity:0!important;visibility:hidden!important;}';
              parent.appendChild(style);
            }
            ensureStyle();

            var boundTracks = typeof WeakSet === 'function' ? new WeakSet() : null;
            function disableTrackList(list) {
              if (!list) return;
              for (var i = 0; i < list.length; i++) {
                var t = list[i];
                if (t && (t.kind === 'subtitles' || t.kind === 'captions') && t.mode !== 'disabled') {
                  try { t.mode = 'disabled'; } catch (e) {}
                }
              }
              if (boundTracks && !boundTracks.has(list)) {
                boundTracks.add(list);
                try {
                  list.addEventListener('change', function () { disableTrackList(list); }, false);
                  list.addEventListener('addtrack', function () { disableTrackList(list); }, false);
                } catch (e) {}
              }
            }

            var btnSelector = '.ytp-subtitles-button[aria-pressed="true"],button.ytmClosedCaptioningButtonButton[aria-pressed="true"]';
            var btnState = typeof WeakMap === 'function' ? new WeakMap() : null;
            var retryTimer = null;

            function scheduleRetry(delay) {
              if (retryTimer) return;
              retryTimer = setTimeout(function () {
                retryTimer = null;
                disableCaptions();
              }, delay);
            }

            function disableCaptions() {
              ensureStyle();
              var videos = document.querySelectorAll('video');
              for (var i = 0; i < videos.length; i++) {
                disableTrackList(videos[i].textTracks);
              }
              var btns = document.querySelectorAll(btnSelector);
              var now = Date.now();
              var nextRetryDelay = 0;
              for (var j = 0; j < btns.length; j++) {
                var btn = btns[j];
                var st = btnState ? btnState.get(btn) : null;
                if (!st) {
                  st = { lastClickAt: 0, clicked: false };
                  if (btnState) btnState.set(btn, st);
                }
                if (st.clicked) continue;
                var elapsed = now - st.lastClickAt;
                if (elapsed >= 400) {
                  st.lastClickAt = now;
                  st.clicked = true;
                  try { btn.click(); } catch (e) {}
                } else {
                  var wait = 400 - elapsed + 20;
                  if (!nextRetryDelay || wait < nextRetryDelay) nextRetryDelay = wait;
                }
              }
              if (nextRetryDelay > 0) scheduleRetry(nextRetryDelay);
            }

            var scheduled = false;
            function scheduleCheck() {
              if (scheduled) return;
              scheduled = true;
              setTimeout(function () {
                scheduled = false;
                disableCaptions();
              }, 120);
            }

            document.addEventListener('loadedmetadata', scheduleCheck, true);
            document.addEventListener('play', scheduleCheck, true);
            document.addEventListener('playing', scheduleCheck, true);
            window.addEventListener('yt-navigate-finish', scheduleCheck, true);
            window.addEventListener('yt-page-data-updated', scheduleCheck, true);
            window.addEventListener('popstate', scheduleCheck, true);
            window.addEventListener('hashchange', scheduleCheck, true);

            var relevantSelector = 'video,.ytp-subtitles-button,button.ytmClosedCaptioningButtonButton';
            function isRelevantMutation(m) {
              if (m.type === 'attributes') {
                return m.target && m.target.nodeType === 1 && m.target.getAttribute('aria-pressed') === 'true' && m.target.matches && m.target.matches('.ytp-subtitles-button,button.ytmClosedCaptioningButtonButton');
              }
              if (m.type === 'childList' && m.addedNodes) {
                for (var i = 0; i < m.addedNodes.length; i++) {
                  var n = m.addedNodes[i];
                  if (!n || n.nodeType !== 1) continue;
                  if ((n.matches && n.matches(relevantSelector)) || (n.querySelector && n.querySelector(relevantSelector))) return true;
                }
              }
              return false;
            }

            if (typeof MutationObserver === 'function') {
              var observer = new MutationObserver(function (mutations) {
                if (!document.getElementById(styleId)) ensureStyle();
                var shouldCheck = false;
                for (var i = 0; i < mutations.length; i++) {
                  var m = mutations[i];
                  if (m.type === 'attributes' && m.target && m.target.nodeType === 1 && m.target.matches && m.target.matches('.ytp-subtitles-button,button.ytmClosedCaptioningButtonButton')) {
                    if (m.target.getAttribute('aria-pressed') === 'true') {
                      shouldCheck = true;
                    } else if (btnState) {
                      btnState.delete(m.target);
                    }
                  } else if (!shouldCheck && isRelevantMutation(m)) {
                    shouldCheck = true;
                  }
                }
                if (shouldCheck) scheduleCheck();
              });
              var root = document.documentElement || document;
              observer.observe(root, {
                childList: true,
                subtree: true,
                attributes: true,
                attributeFilter: ['aria-pressed']
              });
            }

            disableCaptions();
          } catch (e) {}
        })();
        """#
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: captionsWorld)
    }
}

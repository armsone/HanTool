import Foundation
import WebKit
import AppKit

/// AutoShorts integration for HTT-bundled HTD.
///
/// Automatically advances to the next YouTube Short when the active visible video ends or loop-wraps.
/// Only active when HTD is nested inside HTT.app/Contents/Helpers (verifying parent identifier).
/// Default is on; persistent user toggle available via context menu on YouTube Shorts.
enum AutoShorts {
    static let storageKey = "htd.autoShorts.enabled"
    static let menuItemID = NSUserInterfaceItemIdentifier("com.hanstree.HttpsDown.autoShortsToggle")
    static let handlerName = "htdAutoShorts"
    static let expectedParentBundleID = "com.local.screentranslator"

    /// Verified check: HTD is nested inside HTT.app/Contents/Helpers and parent bundle ID matches HTT.
    static var isBundledInHTT: Bool {
        #if HTT_HOST
        // Integrated HanTool build: this module is compiled into the HTT app itself, so Bundle.main is the parent.
        if let id = Bundle.main.bundleIdentifier,
           id == expectedParentBundleID || id.hasPrefix(expectedParentBundleID) {
            return true
        }
        #endif
        let me = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let helpers = me.deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        let parentApp = contents.deletingLastPathComponent()
        guard helpers.lastPathComponent == "Helpers",
              contents.lastPathComponent == "Contents" else {
            return false
        }
        guard parentApp.pathExtension == "app" else {
            return false
        }
        guard let parentBundle = Bundle(url: parentApp),
              let parentID = parentBundle.bundleIdentifier,
              parentID == expectedParentBundleID || parentID.hasPrefix(expectedParentBundleID) else {
            return false
        }
        return true
    }

    /// User-visible persistent on/off control. Defaults to true (on) when key is missing; a stored false remains false.
    static var isEnabled: Bool {
        get {
            if HTDBrowserDefaults.standard.object(forKey: storageKey) == nil {
                return true
            }
            return HTDBrowserDefaults.standard.bool(forKey: storageKey)
        }
        set {
            HTDBrowserDefaults.standard.set(newValue, forKey: storageKey)
        }
    }

    /// YouTube ad auto-skip: independent from Shorts auto-advance. Always on; it acts only while logged out.
    /// A previously stored "htd.youtubeAdSkip.enabled" value is ignored and left untouched.
    static let isAdSkipEnabled = true

    static func adSkipStateJS(_ enabled: Bool) -> String {
        "window.__htdYouTubeAdSkip?.setEnabled(\(enabled));"
    }

    static func isYouTubeHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased() else { return false }
        return h == "www.youtube.com" || h == "youtube.com" || h == "m.youtube.com"
    }

    static func isShortsURL(_ url: URL?) -> Bool {
        guard let url = url, let host = url.host else { return false }
        guard isYouTubeHost(host) else { return false }
        let path = url.path
        return path.hasPrefix("/shorts/") || path == "/shorts"
    }

    static var userScript: WKUserScript {
        WKUserScript(source: scriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }

    @MainActor
    static func install(into ucc: WKUserContentController, model: LoginBrowserModel) {
        guard isBundledInHTT else { return }
        ucc.addUserScript(userScript)
        ucc.add(AutoShortsScriptHandler(model: model), contentWorld: .page, name: handlerName)
    }

    static let scriptSource = #"""
    (function () {
      try {
        if (window.top !== window) return;
        var host = (location.hostname || "").toLowerCase();
        if (host !== "www.youtube.com" && host !== "youtube.com" && host !== "m.youtube.com") return;
        if (window.__htdAutoShortsInstalled) return;
        window.__htdAutoShortsInstalled = true;

        const YT_SHORTS_PATH_PREFIX = "/shorts/";
        const SCAN_INTERVAL_MS = 500;
        const ADVANCE_GUARD_MS = 900;
        const NEAR_END_SECONDS = 0.2;
        const LOOP_WRAP_WINDOW_SECONDS = 0.75;

        // Keep initial false until native state arrives to avoid advancing before saved false loads.
        let enabled = false;
        let scanTimer = null;
        let lastAdvanceAt = 0;
        const boundVideos = new WeakSet();
        const lastPlaybackTimes = new WeakMap();

        function isShortsUrl() {
          var h = (location.hostname || "").toLowerCase();
          if (h !== "www.youtube.com" && h !== "youtube.com" && h !== "m.youtube.com") return false;
          return (location.pathname || "").startsWith(YT_SHORTS_PATH_PREFIX);
        }

        function isUserTyping() {
          const element = document.activeElement;
          if (!element) return false;
          if (element.isContentEditable) return true;

          const tagName = (element.tagName || "").toLowerCase();
          if (["input", "textarea", "select"].includes(tagName)) return true;

          return (element.getAttribute?.("role") || "").toLowerCase() === "textbox";
        }

        function isVisible(element) {
          if (!element) return false;
          const rect = element.getBoundingClientRect?.();
          if (!rect || rect.width <= 0 || rect.height <= 0) return false;

          if (typeof getComputedStyle === "function") {
            const style = getComputedStyle(element);
            if (style.display === "none" || style.visibility === "hidden") return false;
          }
          return true;
        }

        function getActiveVideo() {
          const videos = [...document.querySelectorAll("video")].filter(isVisible);
          if (videos.length === 0) return null;

          const playingVideo = videos.find((video) => !video.paused && !video.ended);
          if (playingVideo) return playingVideo;

          return videos.reduce((largest, video) => {
            const rect = video.getBoundingClientRect();
            const largestRect = largest.getBoundingClientRect();
            return rect.width * rect.height > largestRect.width * largestRect.height
              ? video
              : largest;
          });
        }

        function findNextButton() {
          const selectors = [
            "#navigation-button-down button",
            "button[aria-label='다음 동영상']",
            "button[aria-label='Next video']"
          ];

          for (const selector of selectors) {
            const button = [...document.querySelectorAll(selector)].find(
              (candidate) => isVisible(candidate) && !candidate.disabled
            );
            if (button) return button;
          }
          return null;
        }

        function dispatchArrowDown() {
          const target = document.body || document.documentElement;
          const options = {
            key: "ArrowDown",
            code: "ArrowDown",
            keyCode: 40,
            which: 40,
            bubbles: true,
            cancelable: true
          };
          target.dispatchEvent(new KeyboardEvent("keydown", options));
          target.dispatchEvent(new KeyboardEvent("keyup", options));
        }

        function advanceToNextShort() {
          if (!enabled || !isShortsUrl() || isUserTyping()) return false;

          const now = Date.now();
          if (now - lastAdvanceAt < ADVANCE_GUARD_MS) {
            return false;
          }

          lastAdvanceAt = now;

          const nextButton = findNextButton();
          if (nextButton) {
            nextButton.click();
          } else {
            const activeVideo = getActiveVideo();
            const currentItem = activeVideo ? activeVideo.closest("ytd-reel-video-renderer") : null;
            const nextItem = currentItem ? currentItem.nextElementSibling : null;
            if (nextItem && typeof nextItem.scrollIntoView === "function") {
              nextItem.scrollIntoView({ behavior: "smooth", block: "start" });
            } else {
              dispatchArrowDown();
            }
          }
          return true;
        }

        function onVideoEnded(event) {
          if (!enabled || !isShortsUrl()) return;
          const activeVideo = getActiveVideo();
          if (activeVideo && event.currentTarget !== activeVideo) return;
          advanceToNextShort();
        }

        function onVideoTimeUpdate(event) {
          if (!enabled || !isShortsUrl()) return;
          const video = event.currentTarget;
          const activeVideo = getActiveVideo();
          if (activeVideo && video !== activeVideo) return;

          const duration = Number(video.duration);
          const currentTime = Number(video.currentTime);
          if (!Number.isFinite(duration) || duration <= 0 || !Number.isFinite(currentTime)) return;

          const previousTime = lastPlaybackTimes.get(video);
          lastPlaybackTimes.set(video, currentTime);

          const isNearEnd = duration - currentTime <= NEAR_END_SECONDS;
          const loopWrapped =
            Number.isFinite(previousTime) &&
            previousTime >= duration - LOOP_WRAP_WINDOW_SECONDS &&
            currentTime <= Math.min(LOOP_WRAP_WINDOW_SECONDS, duration * 0.15);

          if (isNearEnd || loopWrapped) advanceToNextShort();
        }

        function bindAvailableVideos() {
          if (!enabled || !isShortsUrl()) return;

          for (const video of document.querySelectorAll("video")) {
            if (boundVideos.has(video)) continue;
            boundVideos.add(video);
            video.addEventListener("ended", onVideoEnded);
            video.addEventListener("timeupdate", onVideoTimeUpdate);
          }
        }

        window.__htdAutoShorts = {
          setEnabled: function (val) {
            enabled = !!val;
            if (enabled) {
              bindAvailableVideos();
            }
          },
          isEnabled: function () {
            return enabled;
          }
        };

        function install() {
          try {
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.htdAutoShorts) {
              window.webkit.messageHandlers.htdAutoShorts.postMessage({ type: "getState" });
            }
          } catch (e) {}

          window.addEventListener("popstate", bindAvailableVideos);
          window.addEventListener("yt-navigate-finish", bindAvailableVideos);
          scanTimer = window.setInterval(bindAvailableVideos, SCAN_INTERVAL_MS);
        }

        function uninstall() {
          if (scanTimer !== null) {
            window.clearInterval(scanTimer);
            scanTimer = null;
          }
          window.removeEventListener("popstate", bindAvailableVideos);
          window.removeEventListener("yt-navigate-finish", bindAvailableVideos);
        }

        install();
        window.addEventListener("beforeunload", uninstall);
      } catch (e) {}
    })();
    """# + "\n" + adSkipScriptSource

    /// Acts only on a confirmed in-player ad of a `/watch` page, and only while the page is positively logged out.
    /// Signed-in pages are always left alone: the page offers no reliable proof that an account is free (not
    /// Premium / Premium Lite). Only booleans are derived from account state; nothing is stored or sent.
    static let adSkipScriptSource = #"""
    (function () {
      try {
        if (window.top !== window) return;
        var host = (location.hostname || "").toLowerCase();
        if (host !== "www.youtube.com" && host !== "youtube.com" && host !== "m.youtube.com") return;
        if (window.__htdYouTubeAdSkip) return;

        const TICK_MS = 250;
        const MAX_AD_SECONDS = 360;
        const SKIP_SELECTOR = ".ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern";

        let enabled = true;      // always on; accountBlockReason() decides whether anything is touched
        let navigating = false;
        let navigationTimer = null;
        let timer = null;
        let observer = null;
        let observedPlayer = null;
        let saved = null;        // { video, rate, muted } while an ad is being fast-forwarded
        let content = null;      // last { video, rate, muted, duration, page } seen outside ads
        let candidate = "";      // ad media must be identical on two checks before seeking
        let lastSkipAt = 0;
        let skipTried = "";      // ad media for which the player's skipAd() was already tried
        let holdUntil = 0;       // after a skip attempt, leave the ad untouched until the next tick
        const SKIP_SETTLE_MS = 200;
        let reason = "off";

        // Returns "" only for an explicit, uncontradicted logged-out page. Anything else blocks.
        function accountBlockReason() {
          const loggedIn = window.ytcfg && typeof window.ytcfg.get === "function"
            ? window.ytcfg.get("LOGGED_IN") : undefined;
          if (loggedIn === true) return "signed-in";
          if (loggedIn !== false) return "login-unknown";
          const responses = [window.ytInitialPlayerResponse,
                             document.querySelector("#movie_player")?.getPlayerResponse?.()];
          if (responses.some((r) => r?.responseContext?.mainAppWebResponseContext?.loggedOut === false)) return "conflict";
          const masthead = document.querySelector("ytd-masthead");
          if (!masthead) return "login-unknown";
          if (masthead.querySelector("#avatar-btn")) return "conflict";
          const logo = window.ytInitialData?.topbar?.desktopTopbarRenderer?.logo?.topbarLogoRenderer?.iconImage?.iconType;
          if (typeof logo === "string" && logo.includes("PREMIUM")) return "conflict";
          return "";
        }

        function write(video, rate, muted) {
          try { if (video.playbackRate !== rate) video.playbackRate = rate; } catch (e) {}
          try { if (video.muted !== muted) video.muted = muted; } catch (e) {}
        }

        function restore(currentVideo) {
          candidate = "";
          skipTried = "";
          holdUntil = 0;
          if (!saved) return;
          const state = saved;
          saved = null;
          write(state.video, state.rate, state.muted);
          const video = currentVideo || document.querySelector("#movie_player video");
          if (video && video !== state.video) write(video, state.rate, state.muted);
        }

        function speedUp(video) {
          for (const rate of [16, 8, 4, 2]) {
            try { if (video.playbackRate !== rate) video.playbackRate = rate; return; } catch (e) {}
          }
        }

        // Tried once per ad media; only called while the player confirms an ad.
        function skipWithPlayer(player, video) {
          if (typeof player.skipAd !== "function") return false;
          const key = video.currentSrc + "|" + video.duration;
          if (skipTried === key) return false;
          skipTried = key;
          try { player.skipAd(); } catch (e) { return false; }
          return true;
        }

        function clickSkip(player) {
          if (Date.now() - lastSkipAt < 500) return false;
          for (const button of player.querySelectorAll(SKIP_SELECTOR)) {
            const rect = button.getBoundingClientRect();
            const style = getComputedStyle(button);
            if (button.disabled || button.getAttribute("aria-disabled") === "true") continue;
            if (rect.width <= 0 || rect.height <= 0 || style.display === "none" ||
                style.visibility === "hidden" || Number(style.opacity) === 0 || style.pointerEvents === "none") continue;
            lastSkipAt = Date.now();
            button.click();
            return true;
          }
          return false;
        }

        // Seek only when the element's media is provably not the video being watched.
        function seekToAdEnd(player, video) {
          const duration = Number(video.duration);
          const contentDuration = Number(player.getDuration?.());
          if (video.readyState < 1 || !Number.isFinite(duration) || duration <= 0 || duration > MAX_AD_SECONDS) return;
          if (!Number.isFinite(contentDuration) || contentDuration <= 0) return;
          if (Math.abs(duration - contentDuration) <= 1) return;
          if (content && content.page === location.href && Math.abs(duration - content.duration) <= 1) return;
          const key = video.currentSrc + "|" + duration;
          if (candidate !== key) { candidate = key; return; }
          if (duration - video.currentTime > 0.3) {
            try { video.currentTime = duration - 0.1; } catch (e) {}
          }
        }

        function check() {
          try {
            if (!enabled) { reason = "off"; restore(); return; }
            if (navigating) { reason = "navigating"; restore(); return; }
            if (location.pathname !== "/watch") { reason = "not-watch-page"; restore(); return; }
            const blocked = accountBlockReason();
            if (blocked) { reason = blocked; content = null; restore(); return; }
            const player = document.querySelector("#movie_player");
            const video = player?.querySelector("video");
            if (!player || !video) { reason = "no-player"; restore(); return; }
            observe(player);

            if (!(player.classList.contains("ad-showing") && player.classList.contains("ad-interrupting"))) {
              reason = "watching";
              if (saved) restore(video);
              candidate = "";
              skipTried = "";
              holdUntil = 0;
              content = { video, rate: video.playbackRate, muted: video.muted,
                          duration: Number(video.duration), page: location.href };
              return;
            }

            reason = "ad";
            if (saved && saved.video !== video) {
              write(saved.video, saved.rate, saved.muted);
              saved.video = video;
              candidate = "";
            }
            // A skip may land on the content video, so re-confirm the ad state on a later tick before acting.
            if (Date.now() < holdUntil) return;
            if (skipWithPlayer(player, video) || clickSkip(player)) {
              holdUntil = Date.now() + SKIP_SETTLE_MS;
              return;
            }
            if (!saved) {
              const before = content && content.video === video && content.page === location.href ? content : null;
              saved = { video, rate: before ? before.rate : video.playbackRate,
                        muted: before ? before.muted : video.muted };
            }
            if (!video.muted) video.muted = true;
            speedUp(video);
            seekToAdEnd(player, video);
          } catch (e) {
            reason = "error";
            restore();
          }
        }

        function observe(player) {
          if (observedPlayer === player) return;
          observer?.disconnect();
          observedPlayer = player;
          observer = new MutationObserver(check);
          observer.observe(player, { attributes: true, attributeFilter: ["class"] });
        }

        function stop() {
          if (timer !== null) { window.clearInterval(timer); timer = null; }
          observer?.disconnect();
          observer = null;
          observedPlayer = null;
          content = null;
          restore();
        }

        function start() {
          if (timer === null) timer = window.setInterval(check, TICK_MS);
          check();
        }

        function setNavigating(value) {
          window.clearTimeout(navigationTimer);
          navigating = value;
          if (value) {
            content = null;
            restore();
            // popstate or an aborted navigation may never report a finish.
            navigationTimer = window.setTimeout(function () { navigating = false; }, 5000);
          } else {
            check();
          }
        }

        function requestState() {
          try { window.webkit?.messageHandlers?.htdAutoShorts?.postMessage({ type: "getState" }); } catch (e) {}
        }

        window.__htdYouTubeAdSkip = {
          setEnabled: function (value) {
            enabled = !!value;
            if (enabled) { start(); } else { stop(); reason = "off"; }
          },
          // Diagnostics: a fixed reason word only, never account data.
          status: function () { return reason; }
        };

        window.addEventListener("yt-navigate-start", function () { setNavigating(true); });
        window.addEventListener("yt-navigate-finish", function () { setNavigating(false); });
        window.addEventListener("popstate", function () { content = null; restore(); check(); });
        window.addEventListener("pagehide", stop);
        window.addEventListener("pageshow", function () {
          window.clearTimeout(navigationTimer);
          navigating = false;
          if (enabled) start();
          requestState();
        });
        start();
        requestState();
      } catch (e) {}
    })();
    """#
}

@MainActor
final class AutoShortsScriptHandler: NSObject, WKScriptMessageHandler {
    weak var model: LoginBrowserModel?

    init(model: LoginBrowserModel) {
        self.model = model
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        model?.receiveAutoShortsMessage(message)
    }
}

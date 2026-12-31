"use strict";

// Video sync core, shared by HanTool's own browser (isolated WKContentWorld) and the browser
// extension (build.sh puts this file in front of autoshorts.js). ASCII only on purpose.
// Delays only the picture: audio and the <video> element are untouched. Frames stay in memory
// and are never read, stored or sent.
(function () {
  if (globalThis.__hantoolVideoSyncCore) return;

  const MAX_DELAY_MS = 1000;
  const POLL_ACTIVE_MS = 1500;
  const POLL_IDLE_MS = 4000;
  const MAX_PENDING = 4;

  // options.requestDelay(): Promise of the delay in ms. A synchronous throw means the host is gone.
  // options.memoryBudget: bytes of buffered frames per page frame.
  // options.holdFirstFrame: freeze the first frame until the sound catches up (else show the original).
  // options.restoreOnInterrupt: seek and end show the original at once; idle pointer keeps syncing.
  // Returns null (original picture only) where the engine cannot do it.
  globalThis.__hantoolVideoSyncCore = function (options) {
    if (!globalThis.HTMLVideoElement?.prototype.requestVideoFrameCallback ||
        typeof globalThis.createImageBitmap !== "function") return null;

    let delay = 0;
    let asked = 0;
    let answered = 0;
    let pointerAt = 0;
    let session = null;
    const blocked = new WeakSet(); // protected, or frames could not be copied

    const usable = (video) =>
      video.isConnected && !blocked.has(video) && !video.mediaKeys && !video.webkitKeys &&
      !video.error && video.videoWidth > 0 &&
      document.visibilityState === "visible" &&
      document.pictureInPictureElement !== video && document.fullscreenElement !== video &&
      video.webkitPresentationMode !== "picture-in-picture" && !video.webkitDisplayingFullscreen &&
      ![...video.textTracks].some((track) => track.mode === "showing");

    const audible = (video) => !video.paused && !video.ended && !video.muted && video.volume > 0;

    // Native controls sit under the canvas, so show the original while they are in use.
    const controlsInUse = (video) =>
      video.controls && video.matches(":hover") &&
      (!options.restoreOnInterrupt || Date.now() - pointerAt < 3000);

    function findVideo() {
      let best = null;
      let bestArea = 0;
      for (const video of document.querySelectorAll("video")) {
        if (!audible(video) || !usable(video)) continue;
        const rect = video.getBoundingClientRect();
        const area = rect.width * rect.height;
        if (area > bestArea && area >= 160 * 90) { best = video; bestArea = area; }
      }
      return best;
    }

    const frameLimit = () => Math.ceil(delay * 0.06) + 6;

    function flush(s) {
      s.generation += 1;
      for (const item of s.queue.splice(0)) item.bitmap.close();
    }

    function hide(s) {
      s.canvas.style.display = "none";
    }

    function stop() {
      const s = session;
      if (!s) return;
      session = null;
      s.video.cancelVideoFrameCallback(s.callback);
      cancelAnimationFrame(s.animation);
      s.events.abort();
      flush(s);
      s.canvas.remove();
      s.canvas.width = s.canvas.height = 0;
    }

    // Puts the canvas exactly over the video, as its next sibling, so captions and controls
    // that the player stacks above the video stay above.
    function place(s) {
      const { video, canvas } = s;
      if (video.nextSibling !== canvas) video.after(canvas);
      const style = getComputedStyle(video);
      Object.assign(canvas.style, {
        display: "block",
        width: `${video.offsetWidth}px`,
        height: `${video.offsetHeight}px`,
        objectFit: style.objectFit,
        objectPosition: style.objectPosition,
        transform: style.transform,
        transformOrigin: style.transformOrigin,
        zIndex: style.zIndex
      });
      const target = video.getBoundingClientRect();
      const current = canvas.getBoundingClientRect();
      const dx = target.left - current.left;
      const dy = target.top - current.top;
      if (Math.abs(dx) > 0.5 || Math.abs(dy) > 0.5) {
        canvas.style.left = `${(parseFloat(canvas.style.left) || 0) + dx}px`;
        canvas.style.top = `${(parseFloat(canvas.style.top) || 0) + dy}px`;
      }
    }

    function capture(s, now, metadata) {
      if (session !== s) return;
      s.callback = s.video.requestVideoFrameCallback((time, data) => capture(s, time, data));
      const { video, generation } = s;
      if (video.paused || video.seeking || !usable(video) || now - s.captured < 14 ||
          s.pending >= MAX_PENDING) return;
      s.captured = now;
      const scale = Math.min(1, Math.sqrt(options.memoryBudget / (frameLimit() * 4 * video.videoWidth * video.videoHeight)));
      const at = metadata?.expectedDisplayTime ?? now;
      const failed = () => { blocked.add(video); if (session === s) stop(); };
      s.pending += 1;
      createImageBitmap(video, {
        resizeWidth: Math.max(2, Math.floor(video.videoWidth * scale)),
        resizeHeight: Math.max(2, Math.floor(video.videoHeight * scale))
      }).then((bitmap) => {
        s.pending -= 1;
        if (session !== s || s.generation !== generation) { bitmap.close(); return; }
        s.queue.push({ at, bitmap });
        while (s.queue.length > frameLimit()) s.queue.shift().bitmap.close();
      }, failed);
    }

    function draw(s, now) {
      if (session !== s) return;
      if (!usable(s.video) || controlsInUse(s.video)) { stop(); return; }
      s.animation = requestAnimationFrame((time) => draw(s, time));
      let frame = null;
      // Nothing on screen yet: hold the first frame while the sound catches up.
      if (options.holdFirstFrame && s.canvas.style.display === "none" && s.queue.length && !s.video.paused) {
        frame = s.queue[0];
      }
      while (s.queue.length && s.queue[0].at + delay <= now) {
        const next = s.queue.shift();
        if (frame && frame !== next) frame.bitmap.close();
        frame = next;
      }
      if (frame) {
        const { bitmap } = frame;
        if (s.canvas.width !== bitmap.width || s.canvas.height !== bitmap.height) {
          s.canvas.width = bitmap.width;
          s.canvas.height = bitmap.height;
        }
        s.context.drawImage(bitmap, 0, 0);
        if (!s.queue.includes(frame)) bitmap.close();
        s.drawn = now;
        place(s);
      } else if (!s.queue.length && now - s.drawn > 500) {
        // Paused, ended or stalled: show the real video again.
        hide(s);
      } else if (s.canvas.style.display !== "none") {
        if (now - s.drawn > delay + 1500) hide(s);
        else place(s);
      }
    }

    function start(video) {
      const canvas = document.createElement("canvas");
      const context = canvas.getContext("2d");
      if (!context) return;
      canvas.setAttribute("aria-hidden", "true");
      canvas.style.cssText = "position:absolute;left:0;top:0;margin:0;padding:0;border:0;pointer-events:none;display:none";
      const events = new AbortController();
      const s = { video, canvas, context, events, queue: [], generation: 0, captured: 0, drawn: 0, pending: 0, callback: 0, animation: 0 };
      session = s;
      const listen = { signal: events.signal };
      const restore = () => { flush(s); hide(s); };
      video.addEventListener("seeking", () => {
        // The extension keeps the last picture while playing, until the new position is due.
        if (options.restoreOnInterrupt || video.paused) restore(); else flush(s);
      }, listen);
      if (options.restoreOnInterrupt) {
        video.addEventListener("ended", restore, listen);
        video.addEventListener("mousemove", () => { if (video.controls) stop(); }, listen);
      }
      for (const name of ["emptied", "error", "enterpictureinpicture", "webkitbeginfullscreen", "webkitpresentationmodechanged"]) {
        video.addEventListener(name, stop, listen);
      }
      for (const name of ["encrypted", "webkitneedkey"]) {
        video.addEventListener(name, () => { blocked.add(video); stop(); }, listen);
      }
      video.after(canvas);
      s.callback = video.requestVideoFrameCallback((time, data) => capture(s, time, data));
      s.animation = requestAnimationFrame((time) => draw(s, time));
    }

    function update() {
      const video = delay > 0 ? findVideo() : null;
      if (session) {
        const old = session.video;
        // A paused video keeps its session so buffered frames drain together with the sound.
        const keep = delay > 0 && usable(old) && !old.muted && old.volume > 0 && (!video || video === old) &&
          !controlsInUse(old);
        if (!keep) stop();
      }
      if (!session && video && !controlsInUse(video)) start(video);
    }

    function setDelay(value) {
      answered = Date.now();
      const next = Math.min(MAX_DELAY_MS, Math.max(0, Number(value) || 0));
      // A changed delay drops the buffer and shows the original until the new one is due.
      if (next !== delay && session) { flush(session); hide(session); }
      delay = next;
      update();
    }

    function tick() {
      const now = Date.now();
      if (answered && now - answered > 8000) delay = 0;
      const playing = document.visibilityState === "visible" &&
        [...document.querySelectorAll("video")].some(audible);
      if (playing && now - asked >= (delay > 0 ? POLL_ACTIVE_MS : POLL_IDLE_MS)) {
        asked = now;
        try {
          Promise.resolve(options.requestDelay()).then(setDelay, () => { delay = 0; stop(); });
        } catch {
          delay = 0; // Extension was reloaded or removed.
          stop();
          clearInterval(timer);
          return;
        }
      }
      update();
    }

    const timer = setInterval(tick, 500);
    // A new playback asks right away instead of waiting for the idle interval.
    document.addEventListener("play", () => { if (delay === 0) asked = 0; tick(); }, true);
    document.addEventListener("mousemove", () => { pointerAt = Date.now(); }, { capture: true, passive: true });
    document.addEventListener("visibilitychange", () => { if (document.visibilityState !== "visible") stop(); });
    window.addEventListener("pagehide", stop);
    return { setDelay, stop };
  };

  // HanTool's own browser: the handler exists only in HanTool's isolated content world. Runs in
  // every frame, so a video inside a cross-origin frame is handled by that frame's own copy.
  const bridge = globalThis.webkit?.messageHandlers?.hantoolVideoSync;
  if (bridge && !globalThis.__hantoolVideoSyncHost) {
    const docId = Math.random().toString(36).slice(2) + Date.now().toString(36);
    globalThis.__hantoolVideoSyncHost = globalThis.__hantoolVideoSyncCore({
      memoryBudget: 160 * 1024 * 1024,
      holdFirstFrame: false,
      restoreOnInterrupt: true,
      requestDelay: () => bridge.postMessage({ docId })
    });
  }
})();

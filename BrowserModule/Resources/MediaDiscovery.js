// HttpsDown media discovery. Injected into every frame of the app's own browser in an ISOLATED content world:
// page scripts cannot see or call the `hdMedia` handler. Reports only candidate video addresses (hints), never
// reads form fields, passwords or cookies, and never starts a download by itself.
(function () {
  'use strict';
  if (window.__hdMediaInstalled) { return; }
  window.__hdMediaInstalled = true;
  var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.hdMedia;
  if (!handler) { return; }

  var MAX_ITEMS = 40;
  var MAX_URL = 4096;
  var FILE_RE = /\.(mp4|m4v|mov|webm|mkv)$/i;
  var HLS_RE = /\.m3u8$/i;
  var DASH_RE = /\.mpd$/i;
  var IMAGE_RE = /\.(gif|png|jpe?g|webp|avif|svg|bmp|ico|heic)$/i;
  var AD_RE = /(doubleclick|googlesyndication|googleadservices|adservice|imasdk|adsystem|adnxs|taboola|outbrain|\/ads?\/|\/vast\/|[?&]ad_?type=)/i;

  var seen = {};
  var items = [];
  var elementSiblingUrls = {}; // Tracks explicit sibling <source> URLs under <video> to suppress resource rediscovery
  var dirty = false;
  // True only while scanElements() reports a muted, looping <video> without native controls (a card/hover preview,
  // not the page's main player). Read by add(); such addresses are reported with preview:true and listed after real videos.
  var curPreview = false;
  function isPreviewVideo(v) { return !!(v && v.loop && v.muted && !v.controls); }
  // Site modules only: the length each address's own <video> element reported once its metadata loaded (seconds, by
  // address), and the main-video length the top page announces through standard metadata (og/schema.org). Read from the
  // page's own state only: nothing is requested and no player data is touched.
  var urlDuration = {};
  var pageDuration = 0;
  function parseDurationValue(v) {
    if (v === null || v === undefined) { return 0; }
    var s = String(v).trim();
    if (!s || s.length > 40) { return 0; }
    var n = 0;
    var iso = /^P(?:\d+Y)?(?:\d+M)?(?:\d+D)?(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)?$/i.exec(s);
    if (iso && /[HMS]/i.test(s)) { n = parseFloat(iso[1] || 0) * 3600 + parseFloat(iso[2] || 0) * 60 + parseFloat(iso[3] || 0); }
    else if (/^\d+(?:\.\d+)?$/.test(s)) { n = parseFloat(s); }
    else {
      var c = /^(?:(\d+):)?(\d{1,2}):(\d{2})$/.exec(s);
      if (c) { n = parseInt(c[1] || '0', 10) * 3600 + parseInt(c[2], 10) * 60 + parseInt(c[3], 10); }
    }
    return (isFinite(n) && n > 0 && n < 1000000) ? n : 0;
  }
  function setPageDuration(n) {
    if (n > 0 && n !== pageDuration) { pageDuration = n; dirty = true; }
  }
  function scanDeclaredDuration() {
    try {
      if (window !== window.top) { return; }
      var metas = document.querySelectorAll('meta[property="video:duration"], meta[property="og:video:duration"], meta[itemprop="duration"]');
      for (var i = 0; i < metas.length && i < 6; i++) {
        var n = parseDurationValue(metas[i].getAttribute('content'));
        if (n) { setPageDuration(n); return; }
      }
    } catch (e) {}
  }
  var ticks = 0;
  var lastHref = location.href;
  var resSeen = 0;   // resource-timing entries already processed (the buffer is append-only)

  // Cache parsed LD+JSON scripts by element & content to avoid reparsing unchanged scripts on every burst
  var parsedScriptCache = new WeakMap();

  // Async thumbnail fetch / decode management
  var thumbCache = {}; // resolvedUrl -> dataUrl
  var inFlightThumbs = {}; // resolvedUrl -> boolean
  var inflightCount = 0;
  var MAX_INFLIGHT = 4;
  var MAX_CACHE_ENTRIES = 40;
  var MAX_POSTER_URLS = 40;
  var attemptedPosterCount = 0;
  var attemptedPosters = {}; // resolvedUrl -> boolean
  var cacheOrder = [];
  var pageResetGeneration = 0;

  // HLS master manifest metadata caching and inspection
  var hlsMasterVariants = {}; // masterUrl -> array of variantUrls
  var hlsVariantToMaster = {}; // variantUrl -> masterUrl
  var hlsMasterFlags = {}; // masterUrl -> boolean
  var hlsMasterHeights = {}; // masterUrl -> distinct RESOLUTION heights (descending) declared by the master playlist
  var hlsVariantHeights = {}; // variantUrl -> RESOLUTION height declared by its master playlist
  var attemptedHlsMasters = {}; // masterUrl -> boolean
  var attemptedHlsMasterCount = 0;
  var MAX_HLS_MASTER_REQUESTS = 6;
  var inFlightHlsMasters = {}; // masterUrl -> boolean
  var inflightHlsCount = 0;
  var MAX_INFLIGHT_HLS = 2;

  // Shared reusable canvas for generating small thumbnails (bounded to <= 120x120 JPEG)
  var thumbCanvas = null;

  function setThumbCache(url, dataUrl) {
    if (!thumbCache[url]) {
      cacheOrder.push(url);
      if (cacheOrder.length > MAX_CACHE_ENTRIES) {
        var evicted = cacheOrder.shift();
        delete thumbCache[evicted];
      }
    }
    thumbCache[url] = dataUrl;
  }

  function isPrivateOrLocalHost(hostname) {
    if (!hostname || typeof hostname !== 'string') { return true; }
    var h = hostname.toLowerCase().trim();
    if (h === 'localhost' || h === '127.0.0.1' || h === '::1' || h.endsWith('.local') || h.endsWith('.internal')) {
      return true;
    }
    // Check IPv4 private ranges: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16
    var m = h.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
    if (m) {
      var o1 = parseInt(m[1], 10);
      var o2 = parseInt(m[2], 10);
      if (o1 === 10) { return true; }
      if (o1 === 127) { return true; }
      if (o1 === 169 && o2 === 254) { return true; }
      if (o1 === 172 && o2 >= 16 && o2 <= 31) { return true; }
      if (o1 === 192 && o2 === 168) { return true; }
      if (o1 === 0) { return true; }
    }
    return false;
  }

  function parseHlsMasterManifest(text, baseUrl) {
    if (!text || typeof text !== 'string') { return null; }
    if (text.indexOf('#EXTM3U') === -1) { return null; }
    var isMaster = false;
    var variants = [];
    var heights = {};   // variantUrl -> RESOLUTION height declared in the master playlist
    var lines = text.split(/\r?\n/);
    var waitingForUri = false;
    var pendingHeight = 0;
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i].trim();
      if (!line) { continue; }
      if (line.indexOf('#EXT-X-STREAM-INF:') === 0 || line.indexOf('#EXT-X-I-FRAME-STREAM-INF:') === 0) {
        isMaster = true;
        waitingForUri = true;
        pendingHeight = 0;
        if (line.indexOf('#EXT-X-STREAM-INF:') === 0) {
          var resMatch = line.match(/RESOLUTION=(\d{2,5})x(\d{2,5})/i);
          if (resMatch) {
            var rh = parseInt(resMatch[2], 10);
            if (rh >= 1 && rh <= 32768) { pendingHeight = rh; }
          }
        }
        // Check for URI attribute in I-FRAME-STREAM-INF
        var uriAttrMatch = line.match(/URI=["']?([^"',\s]+)["']?/);
        if (uriAttrMatch && uriAttrMatch[1]) {
          try {
            var vUrl = new URL(uriAttrMatch[1], baseUrl);
            if (vUrl.protocol === 'http:' || vUrl.protocol === 'https:') {
              variants.push(vUrl.href);
            }
          } catch (e) {}
        }
        continue;
      }
      if (waitingForUri) {
        if (line.charAt(0) !== '#') {
          waitingForUri = false;
          try {
            var vUrl2 = new URL(line, baseUrl);
            if (vUrl2.protocol === 'http:' || vUrl2.protocol === 'https:') {
              variants.push(vUrl2.href);
              if (pendingHeight) { heights[vUrl2.href] = Math.max(heights[vUrl2.href] || 0, pendingHeight); }
            }
          } catch (e) {}
        }
      }
    }
    if (!isMaster) { return null; }
    var distinct = [];
    for (var hk in heights) {
      if (Object.prototype.hasOwnProperty.call(heights, hk) && distinct.indexOf(heights[hk]) < 0) { distinct.push(heights[hk]); }
    }
    distinct.sort(function (a, b) { return b - a; });
    return { variants: variants, heights: heights, distinct: distinct.slice(0, 12) };
  }

  function requestHlsMasterFetch(masterUrl) {
    if (!masterUrl || inflightHlsCount >= MAX_INFLIGHT_HLS || inFlightHlsMasters[masterUrl]) { return; }
    if (attemptedHlsMasters[masterUrl]) { return; }
    if (attemptedHlsMasterCount >= MAX_HLS_MASTER_REQUESTS) { return; }

    var parsedUrl;
    try {
      parsedUrl = new URL(masterUrl);
      if (parsedUrl.protocol !== 'http:' && parsedUrl.protocol !== 'https:') { return; }
      if (isPrivateOrLocalHost(parsedUrl.hostname)) { return; }
    } catch (e) {
      return;
    }

    attemptedHlsMasters[masterUrl] = true;
    attemptedHlsMasterCount++;

    var currentGen = pageResetGeneration;
    var currentPageHref = location.href;
    inFlightHlsMasters[masterUrl] = true;
    inflightHlsCount++;

    var controller = null;
    var timeoutId = null;
    if (typeof AbortController !== 'undefined') {
      controller = new AbortController();
      timeoutId = setTimeout(function () {
        try { controller.abort(); } catch (e) {}
      }, 5000);
    }

    var fetchOpt = {
      credentials: 'omit',
      referrerPolicy: 'no-referrer',
      redirect: 'error',
      mode: 'cors',
      signal: controller ? controller.signal : undefined
    };

    fetch(masterUrl, fetchOpt).then(function (resp) {
      if (!resp.ok) { throw new Error('Not ok'); }
      var clenStr = resp.headers.get('content-length');
      if (clenStr) {
        var clen = parseInt(clenStr, 10);
        if (clen > 262144) { // Cap master playlist response to 256KB
          throw new Error('Playlist too large');
        }
      }

      if (!resp.body || typeof resp.body.getReader !== 'function') {
        return resp.text().then(function (txt) {
          if (txt.length > 262144) { throw new Error('Text too large'); }
          return txt;
        });
      }

      var reader = resp.body.getReader();
      var receivedBytes = 0;
      var chunks = [];
      var decoder = new TextDecoder();
      var resultText = '';

      function readChunk() {
        return reader.read().then(function (res) {
          if (res.done) {
            return resultText;
          }
          var val = res.value;
          receivedBytes += val.length;
          if (receivedBytes > 262144) {
            try { reader.cancel(); } catch (e) {}
            throw new Error('Bytes exceeded 262144');
          }
          resultText += decoder.decode(val, { stream: true });
          return readChunk();
        });
      }

      return readChunk();
    }).then(function (manifestText) {
      if (timeoutId) { clearTimeout(timeoutId); }
      delete inFlightHlsMasters[masterUrl];
      inflightHlsCount = Math.max(0, inflightHlsCount - 1);

      if (pageResetGeneration !== currentGen || location.href !== currentPageHref) {
        return;
      }

      var parsed = parseHlsMasterManifest(manifestText, masterUrl);
      if (parsed) {
        var variants = parsed.variants;
        hlsMasterFlags[masterUrl] = true;
        hlsMasterVariants[masterUrl] = variants;
        hlsMasterHeights[masterUrl] = parsed.distinct;
        for (var i = 0; i < variants.length; i++) {
          hlsVariantToMaster[variants[i]] = masterUrl;
          if (parsed.heights[variants[i]]) { hlsVariantHeights[variants[i]] = parsed.heights[variants[i]]; }
        }

        // Update any existing items that match this master or its variants
        var updated = false;
        for (var j = 0; j < items.length; j++) {
          var item = items[j];
          if (item.url === masterUrl) {
            if (!item.isMaster) {
              item.isMaster = true;
              updated = true;
            }
            if (parsed.distinct.length > 0) {
              item.variantHeights = parsed.distinct;
              if (!item.reportedHeight || item.reportedHeight < parsed.distinct[0]) { item.reportedHeight = parsed.distinct[0]; }
              updated = true;
            }
          } else if (hlsVariantToMaster[item.url] === masterUrl) {
            if (item.masterURL !== masterUrl) {
              item.masterURL = masterUrl;
              updated = true;
            }
            var vh = hlsVariantHeights[item.url];
            if (vh && !item.reportedHeight) {
              item.reportedHeight = vh;
              updated = true;
            }
          }
        }
        if (updated) {
          dirty = true;
          send(false);
        }
      }
    }).catch(function () {
      if (timeoutId) { clearTimeout(timeoutId); }
      delete inFlightHlsMasters[masterUrl];
      inflightHlsCount = Math.max(0, inflightHlsCount - 1);
    });
  }

  // Best-effort size of a direct video file (HEAD, response header only, nothing is downloaded). It only works when the
  // server answers this page's origin (same origin or CORS); otherwise the size simply stays unknown. Bounded and finite.
  var attemptedSizeProbes = {}; // url -> true
  var sizeProbeQueue = []; // items waiting for a free probe slot
  var sizeProbeCount = 0;
  var inflightSizeProbes = 0;
  var MAX_SIZE_PROBES = 16;
  var MAX_INFLIGHT_SIZE = 2;
  function requestFileSize(item) {
    if (!item || !item.url || item.sizeBytes || attemptedSizeProbes[item.url]) { return; }
    if (sizeProbeCount >= MAX_SIZE_PROBES) { return; }
    if (typeof fetch !== 'function') { return; }
    if (inflightSizeProbes >= MAX_INFLIGHT_SIZE) {
      // Keep it for later: the next finished probe starts the oldest waiting one.
      if (sizeProbeQueue.indexOf(item) < 0 && sizeProbeQueue.length < MAX_SIZE_PROBES) { sizeProbeQueue.push(item); }
      return;
    }
    var parsedUrl;
    try {
      parsedUrl = new URL(item.url);
      if (parsedUrl.protocol !== 'http:' && parsedUrl.protocol !== 'https:') { return; }
      if (isPrivateOrLocalHost(parsedUrl.hostname)) { return; }
    } catch (e) { return; }
    attemptedSizeProbes[item.url] = true;
    sizeProbeCount++;
    inflightSizeProbes++;
    var currentGen = pageResetGeneration;
    var currentPageHref = location.href;
    var controller = null;
    var timeoutId = null;
    if (typeof AbortController !== 'undefined') {
      controller = new AbortController();
      timeoutId = setTimeout(function () { try { controller.abort(); } catch (e) {} }, 5000);
    }
    var done = function () {
      if (timeoutId) { clearTimeout(timeoutId); }
      inflightSizeProbes = Math.max(0, inflightSizeProbes - 1);
      var next = sizeProbeQueue.shift();
      if (next && items.indexOf(next) >= 0) { requestFileSize(next); }
    };
    fetch(item.url, {
      method: 'HEAD',
      credentials: 'omit',
      redirect: 'error',
      mode: 'cors',
      signal: controller ? controller.signal : undefined
    }).then(function (resp) {
      done();
      if (!resp.ok || pageResetGeneration !== currentGen || location.href !== currentPageHref) { return; }
      var n = parseInt(resp.headers.get('content-length') || '', 10);
      // 2 KB .. 2 TB: smaller answers are error pages / stubs, not a video.
      if (!(n >= 2048 && n <= 2199023255552)) { return; }
      item.sizeBytes = n;
      dirty = true;
      send(false);
    }).catch(function () { done(); });
  }

  function renderThumbnail(source) {
    if (!source) { return null; }
    try {
      var w = source.naturalWidth || source.videoWidth || source.width || 0;
      var h = source.naturalHeight || source.videoHeight || source.height || 0;
      if (w <= 0 || h <= 0) { return null; }
      var maxDim = 120;
      var scale = Math.min(maxDim / w, maxDim / h, 1);
      var tw = Math.max(1, Math.round(w * scale));
      var th = Math.max(1, Math.round(h * scale));
      if (!thumbCanvas) {
        thumbCanvas = document.createElement('canvas');
      }
      thumbCanvas.width = tw;
      thumbCanvas.height = th;
      var ctx = thumbCanvas.getContext('2d');
      if (!ctx) { return null; }
      ctx.drawImage(source, 0, 0, tw, th);
      var dataUrl = thumbCanvas.toDataURL('image/jpeg', 0.7);
      if (dataUrl && dataUrl.length <= 49152) {
        return dataUrl;
      }
    } catch (e) {
      // CORS taint or decoding issue; return null safely without throwing
    }
    return null;
  }

  function resolvePosterUrl(posterUrl) {
    if (!posterUrl || typeof posterUrl !== 'string') { return null; }
    try {
      var u = new URL(posterUrl, document.baseURI);
      if (u.protocol === 'http:' || u.protocol === 'https:') {
        return u.href;
      }
    } catch (e) {}
    return null;
  }

  function requestPosterFetch(fullUrl, targetItem) {
    if (!fullUrl || inflightCount >= MAX_INFLIGHT || inFlightThumbs[fullUrl]) { return; }
    if (attemptedPosters[fullUrl]) { return; }
    if (attemptedPosterCount >= MAX_POSTER_URLS) { return; }
    // Only same-origin HTTP(S) requests
    try {
      var u = new URL(fullUrl);
      if (u.origin !== location.origin) { return; }
    } catch (e) { return; }

    attemptedPosters[fullUrl] = true;
    attemptedPosterCount++;

    var currentGen = pageResetGeneration;
    var currentPageHref = location.href;
    inFlightThumbs[fullUrl] = true;
    inflightCount++;

    var controller = null;
    var timeoutId = null;
    if (typeof AbortController !== 'undefined') {
      controller = new AbortController();
      timeoutId = setTimeout(function () {
        try { controller.abort(); } catch (e) {}
      }, 5000);
    }

    var fetchOpt = {
      credentials: 'omit',
      referrerPolicy: 'no-referrer',
      redirect: 'error',
      mode: 'same-origin',
      signal: controller ? controller.signal : undefined
    };

    fetch(fullUrl, fetchOpt).then(function (resp) {
      if (!resp.ok) { throw new Error('Not ok'); }
      var ctype = (resp.headers.get('content-type') || '').toLowerCase().trim();
      // Require exact raster MIME (reject empty)
      var validMimes = ['image/jpeg', 'image/jpg', 'image/png', 'image/webp'];
      var isExactRaster = false;
      for (var m = 0; m < validMimes.length; m++) {
        if (ctype === validMimes[m] || ctype.indexOf(validMimes[m] + ';') === 0) {
          isExactRaster = true;
          break;
        }
      }
      if (!isExactRaster) {
        throw new Error('Unsupported or empty image type');
      }

      var clenStr = resp.headers.get('content-length');
      if (clenStr) {
        var clen = parseInt(clenStr, 10);
        if (clen > 524288) {
          throw new Error('Image too large');
        }
      }

      if (!resp.body || typeof resp.body.getReader !== 'function') {
        throw new Error('ReadableStream not supported');
      }

      var reader = resp.body.getReader();
      var receivedBytes = 0;
      var chunks = [];

      function readChunk() {
        return reader.read().then(function (res) {
          if (res.done) {
            var combined = new Uint8Array(receivedBytes);
            var offset = 0;
            for (var c = 0; c < chunks.length; c++) {
              combined.set(chunks[c], offset);
              offset += chunks[c].length;
            }
            return new Blob([combined], { type: ctype.split(';')[0] });
          }
          var val = res.value;
          receivedBytes += val.length;
          if (receivedBytes > 524288) {
            try { reader.cancel(); } catch (e) {}
            throw new Error('Bytes exceeded 524288');
          }
          chunks.push(val);
          return readChunk();
        });
      }

      return readChunk();
    }).then(function (blob) {
      if (timeoutId) { clearTimeout(timeoutId); }
      if (blob.size > 524288) { throw new Error('Blob too large'); }
      return new Promise(function (resolve, reject) {
        var blobUrl = URL.createObjectURL(blob);
        var img = new Image();
        img.onload = function () {
          try {
            var dataUrl = renderThumbnail(img);
            URL.revokeObjectURL(blobUrl);
            resolve(dataUrl);
          } catch (err) {
            URL.revokeObjectURL(blobUrl);
            reject(err);
          }
        };
        img.onerror = function () {
          URL.revokeObjectURL(blobUrl);
          reject(new Error('Image decode error'));
        };
        img.src = blobUrl;
      });
    }).then(function (dataUrl) {
      delete inFlightThumbs[fullUrl];
      inflightCount = Math.max(0, inflightCount - 1);
      if (!dataUrl) { return; }

      // Verify same page and reset generation before attaching or updating cache
      if (pageResetGeneration !== currentGen || location.href !== currentPageHref) {
        return;
      }
      setThumbCache(fullUrl, dataUrl);

      var updatedAny = false;
      for (var i = 0; i < items.length; i++) {
        var it = items[i];
        if (targetItem && it !== targetItem) { continue; }
        if (!it.thumbnail && it._posterUrl === fullUrl) {
          it.thumbnail = dataUrl;
          updatedAny = true;
        }
      }
      if (updatedAny) {
        dirty = true;
        send(false);
      }
    }).catch(function () {
      if (timeoutId) { clearTimeout(timeoutId); }
      delete inFlightThumbs[fullUrl];
      inflightCount = Math.max(0, inflightCount - 1);
    });
  }

  function getElementThumbnail(v) {
    if (!v) { return null; }
    // Render current video frame if ready (use only matching currentSrc for actual video frames)
    if (v.readyState >= 2 && v.videoWidth > 0 && v.videoHeight > 0) {
      var vCurrentSrc = v.currentSrc || '';
      if (vCurrentSrc) {
        if (thumbCache['frame:' + vCurrentSrc]) {
          return thumbCache['frame:' + vCurrentSrc];
        }
        var resVid = renderThumbnail(v);
        if (resVid) {
          setThumbCache('frame:' + vCurrentSrc, resVid);
          return resVid;
        }
      }
    }
    return null;
  }

  function getPosterThumbnailByUrl(posterUrl) {
    var resolved = resolvePosterUrl(posterUrl);
    if (!resolved) { return null; }
    if (thumbCache[resolved]) {
      return thumbCache[resolved];
    }
    try {
      var imgs = document.images;
      for (var i = 0; i < imgs.length && i < 50; i++) {
        var img = imgs[i];
        if (img && (img.src === resolved || img.currentSrc === resolved || img.src === posterUrl || img.currentSrc === posterUrl) && img.complete && img.naturalWidth > 0) {
          var res = renderThumbnail(img);
          if (res) {
            setThumbCache(resolved, res);
            return res;
          }
        }
      }
    } catch (e) {}

    return null;
  }

  function label(el) {
    var t = '';
    if (el && el.getAttribute) { t = el.getAttribute('title') || el.getAttribute('aria-label') || ''; }
    if (!t) { t = document.title || ''; }
    return String(t).replace(/[\u0000-\u001f\u007f]/g, ' ').trim().slice(0, 200);
  }

  function add(raw, source, title, mime, thumbnail, posterUrl, domId, reportedWidth, reportedHeight) {
    if (typeof raw !== 'string' || !raw || raw.length > MAX_URL) { return; }
    var u;
    try { u = new URL(raw, document.baseURI); } catch (e) { return; }
    if (u.protocol === 'blob:') {
      // MediaSource playback: the blob address cannot be fetched outside this page. Reported as unsupported only.
      // When multiple players share same host and no unique address, stop sending blob thumbnail.
      var blobKey = 'blob:' + (domId || '');
      if (source !== 'element' || seen[blobKey]) { return; }
      seen[blobKey] = 1;
      items.push({ url: '', kind: 'blob', source: source, title: title, thumbnail: null, preview: curPreview, _posterUrl: posterUrl || null, domId: domId || null, reportedWidth: reportedWidth || null, reportedHeight: reportedHeight || null });
      dirty = true;
      return;
    }
    if (u.protocol !== 'http:' && u.protocol !== 'https:') { return; }
    u.hash = '';
    var path = u.pathname;
    if (IMAGE_RE.test(path) || AD_RE.test(u.href)) { return; }
    // Suppress matching resource rediscovery from surfacing sibling sources already bound to a video element
    if (source === 'resource' && elementSiblingUrls[u.href]) { return; }
    var m = String(mime || '').toLowerCase();
    var kind = null;
    if (HLS_RE.test(path) || m.indexOf('mpegurl') >= 0) { kind = 'hls'; }
    else if (DASH_RE.test(path) || m.indexOf('dash+xml') >= 0) { kind = 'dash'; }
    else if (FILE_RE.test(path) || m.indexOf('video/') === 0) { kind = 'file'; }
    else if (source === 'element') { kind = 'element'; }
    if (!kind) { return; }

    var resolvedThumb = thumbnail || null;
    var currentMaster = hlsVariantToMaster[u.href] || null;
    var isMaster = !!hlsMasterFlags[u.href];

    if (seen[u.href]) {
      // Promote source element > resource > metadata for duplicate irrespective of thumbnail and cap
      for (var k = 0; k < items.length; k++) {
        if (items[k].url === u.href) {
          var order = { element: 3, resource: 2, metadata: 1 };
          if ((order[source] || 0) > (order[items[k].source] || 0)) {
            items[k].source = source;
            if (kind && kind !== 'element') { items[k].kind = kind; }
            dirty = true;
          }
          if (domId && !items[k].domId) {
            items[k].domId = domId;
            dirty = true;
          }
          // Preview status comes from <video> elements only: a card preview marks the address, any real player or
          // official link using the same address clears it for good. Resource entries do not decide either way.
          if (source === 'element' && curPreview) {
            if (!items[k].preview && !items[k]._notPreview) { items[k].preview = true; dirty = true; }
          } else if (source !== 'resource') {
            items[k]._notPreview = true;
            if (items[k].preview) { items[k].preview = false; dirty = true; }
          }
          if (reportedWidth && (!items[k].reportedWidth || reportedWidth > items[k].reportedWidth)) {
            items[k].reportedWidth = reportedWidth;
            dirty = true;
          }
          if (reportedHeight && (!items[k].reportedHeight || reportedHeight > items[k].reportedHeight)) {
            items[k].reportedHeight = reportedHeight;
            dirty = true;
          }
          if (posterUrl && !items[k]._posterUrl) {
            items[k]._posterUrl = posterUrl;
          }
          if (resolvedThumb && !items[k].thumbnail) {
            items[k].thumbnail = resolvedThumb;
            dirty = true;
          }
          if (currentMaster && !items[k].masterURL) {
            items[k].masterURL = currentMaster;
            dirty = true;
          }
          if (isMaster && !items[k].isMaster) {
            items[k].isMaster = true;
            dirty = true;
          }
          if (posterUrl && !items[k].thumbnail && !thumbCache[posterUrl]) {
            requestPosterFetch(posterUrl, items[k]);
          }
          if (kind === 'hls' && !isMaster && !currentMaster) {
            requestHlsMasterFetch(u.href);
          }
          if (items[k].kind === 'file' && !items[k].sizeBytes) { requestFileSize(items[k]); }
          break;
        }
      }
      return;
    }

    // Cap enforcement after duplicate lookup
    if (items.length >= MAX_ITEMS) {
      if (source === 'element' || source === 'resource') {
        var metaIdx = -1;
        for (var mi = 0; mi < items.length; mi++) {
          if (items[mi].source === 'metadata') {
            metaIdx = mi;
            break;
          }
        }
        if (metaIdx >= 0) {
          var evicted = items.splice(metaIdx, 1)[0];
          if (evicted && evicted.url) {
            delete seen[evicted.url];
          }
        } else {
          return;
        }
      } else {
        return;
      }
    }

    seen[u.href] = 1;
    var newItem = {
      url: u.href,
      kind: kind,
      source: source,
      title: typeof title === 'function' ? title() : title,
      thumbnail: resolvedThumb,
      preview: source === 'element' && curPreview,
      _notPreview: source !== 'resource' && !curPreview,
      _posterUrl: posterUrl || null,
      domId: domId || null,
      reportedWidth: reportedWidth || null,
      reportedHeight: reportedHeight || null,
      masterURL: currentMaster,
      isMaster: isMaster,
      variantHeights: isMaster && hlsMasterHeights[u.href] && hlsMasterHeights[u.href].length ? hlsMasterHeights[u.href] : null,
      sizeBytes: null
    };
    if (!newItem.reportedHeight) {
      if (newItem.variantHeights) { newItem.reportedHeight = newItem.variantHeights[0]; }
      else if (hlsVariantHeights[u.href]) { newItem.reportedHeight = hlsVariantHeights[u.href]; }
    }
    items.push(newItem);
    if (kind === 'file') { requestFileSize(newItem); }
    if (posterUrl && !resolvedThumb && !thumbCache[posterUrl]) {
      requestPosterFetch(posterUrl, newItem);
    }
    if (kind === 'hls' && !isMaster && !currentMaster) {
      requestHlsMasterFetch(u.href);
    }
    dirty = true;
  }

  var docNonce = Math.random().toString(36).slice(2, 10) + Math.random().toString(36).slice(2, 6);
  var nextDomElementId = 1;
  function getOrCreateDomId(el) {
    if (!el) { return null; }
    try {
      if (!el.__hdDomId) {
        el.__hdDomId = 'hd_' + docNonce + '_' + (nextDomElementId++);
      }
      return el.__hdDomId;
    } catch (e) {
      return null;
    }
  }

  function parseDim(dimVal) {
    if (dimVal === null || dimVal === undefined) { return null; }
    var n = parseInt(dimVal, 10);
    return (n >= 1 && n <= 32768 && !isNaN(n)) ? n : null;
  }

  function parseQualityFromLabel(text) {
    if (!text || typeof text !== 'string') { return null; }
    var m = text.match(/\b(2160|1440|1080|720|480|360|240)[pP]?\b/);
    if (m) {
      return parseInt(m[1], 10);
    }
    // File names such as "clip_1080.mp4" / "movie-720p.webm" (the digits sit between separators the \b rule above skips).
    var fm = text.match(/[_\-.](2160|1440|1080|720|480|360|240)p?(?=[_\-.\/?&]|$)/i);
    if (fm) { return parseInt(fm[1], 10); }
    if (/\b(4k|uhd)\b/i.test(text)) { return 2160; }
    if (/\b(2k|qhd)\b/i.test(text)) { return 1440; }
    if (/\b(fhd)\b/i.test(text)) { return 1080; }
    if (/\b(hd)\b/i.test(text)) { return 720; }
    if (/\b(sd)\b/i.test(text)) { return 480; }
    return null;
  }

  // Match media URLs to exact page links containing an image <a href=mediaURL><img>
  var matchedLinkImages = {}; // normalizedMediaUrl -> { thumb: dataUrl, alt: string, title: string, domId: string }

  function normalizeUrlForMatch(raw) {
    if (!raw || typeof raw !== 'string') { return null; }
    try {
      var u = new URL(raw, document.baseURI);
      if (u.protocol === 'http:' || u.protocol === 'https:') {
        u.hash = '';
        return u.href;
      }
    } catch (e) {}
    return null;
  }

  function scanLinkImages() {
    var nextMatched = {};
    var ambiguous = {};
    var links = document.getElementsByTagName('a');
    for (var i = 0; i < links.length && i < 300; i++) {
      var a = links[i];
      var href = a.getAttribute('href');
      if (!href) { continue; }
      var normHref = normalizeUrlForMatch(href);
      if (!normHref) { continue; }

      // Check positive laid-out size (can be below fold)
      var rect = a.getBoundingClientRect();
      if ((rect.width <= 0 && a.offsetWidth <= 0) || (rect.height <= 0 && a.offsetHeight <= 0)) {
        continue;
      }

      // Match exact href against existing discovered items even for extensionless/PHP media. Do not create unverified media candidates.
      if (!seen[normHref]) {
        continue;
      }

      var imgs = a.getElementsByTagName('img');
      if (!imgs || imgs.length === 0) { continue; }
      var img = imgs[0];
      if (!img) { continue; }

      if (ambiguous[normHref]) {
        continue;
      }
      if (nextMatched[normHref]) {
        if (matchedLinkImages[normHref]) {
          dirty = true;
        }
        delete nextMatched[normHref];
        ambiguous[normHref] = true;
        continue;
      }

      var altText = (img.getAttribute('alt') || a.getAttribute('title') || a.getAttribute('aria-label') || '').trim();
      if (altText.length > 200) { altText = altText.slice(0, 200); }

      var domId = getOrCreateDomId(img) || getOrCreateDomId(a);

      // Avoid repeatedly rendering same decoded image every tick (reuse if same img/currentSrc)
      var prev = matchedLinkImages[normHref];
      var currentSrc = img.currentSrc || img.src || '';
      var thumb = null;

      if (prev && prev._img === img && prev._src === currentSrc && prev.thumb) {
        thumb = prev.thumb;
      } else if (img.complete && img.naturalWidth > 0) {
        thumb = renderThumbnail(img);
      }

      // Check if dirty on meaningful change (new association or newly decoded thumbnail)
      if (!prev || (!prev.thumb && thumb) || (prev.alt !== altText) || (prev.domId !== domId)) {
        dirty = true;
      }

      nextMatched[normHref] = {
        thumb: thumb,
        alt: altText,
        domId: domId,
        _img: img,
        _src: currentSrc
      };
    }

    matchedLinkImages = nextMatched;
  }


  function scanElements() {
    var vids = document.getElementsByTagName('video');
    try {
    for (var i = 0; i < vids.length && i < 50; i++) {
      var v = vids[i];
      var t = label(v);
      curPreview = isPreviewVideo(v);
      var domId = getOrCreateDomId(v);
      var posterResolved = resolvePosterUrl(v.poster);
      var posterThumb = posterResolved ? getPosterThumbnailByUrl(posterResolved) : null;
      var frameThumb = getElementThumbnail(v);
      var currentSrcThumb = frameThumb || posterThumb;

      var vW = parseDim(v.videoWidth);
      var vH = parseDim(v.videoHeight);

      // Track sibling sources under this video element
      var srcs = v.getElementsByTagName('source');
      var siblingList = [];
      for (var j = 0; j < srcs.length && j < 20; j++) {
        var sRaw = srcs[j].src;
        if (sRaw && typeof sRaw === 'string') {
          try {
            var su = new URL(sRaw, document.baseURI);
            if (su.protocol === 'http:' || su.protocol === 'https:') {
              su.hash = '';
              elementSiblingUrls[su.href] = true;
              var sLabel = srcs[j].getAttribute('label') || srcs[j].getAttribute('title') || '';
              var sW = parseDim(srcs[j].getAttribute('width')) || null;
              var sH = parseDim(srcs[j].getAttribute('height')) || parseQualityFromLabel(sLabel) || parseQualityFromLabel(su.href) || null;
              var isCurrent = !!(v.currentSrc && su.href === v.currentSrc);
              siblingList.push({
                url: su.href,
                type: srcs[j].type || '',
                thumb: isCurrent ? currentSrcThumb : posterThumb,
                width: sW || (isCurrent ? vW : null),
                height: sH || (isCurrent ? vH : null)
              });
            }
          } catch (e) {}
        }
      }

      // If video has a valid currentSrc or direct src, add that first
      if (v.currentSrc) {
        var curH = parseQualityFromLabel(v.currentSrc) || vH;
        add(v.currentSrc, 'element', t, '', currentSrcThumb, posterResolved, domId, vW, curH);
      }
      if (v.currentSrc && v.readyState >= 1 && isFinite(v.duration) && v.duration > 0) {
        try {
          var cu = new URL(v.currentSrc, document.baseURI); cu.hash = '';
          if (urlDuration[cu.href] !== v.duration) { urlDuration[cu.href] = v.duration; dirty = true; }
        } catch (e) {}
      }
      if (v.src && v.src !== v.currentSrc) {
        var srcH = parseQualityFromLabel(v.src) || (v.currentSrc ? null : vH);
        var srcW = v.currentSrc ? null : vW;
        add(v.src, 'element', t, '', posterThumb, posterResolved, domId, srcW, srcH);
      }

      // If no currentSrc / direct src was added, or to expose the best/explicit sibling sources:
      for (var k = 0; k < siblingList.length; k++) {
        var sib = siblingList[k];
        add(sib.url, 'element', t, sib.type, sib.thumb, posterResolved, domId, sib.width, sib.height);
      }
    }
    } finally { curPreview = false; }
  }

  function isVideoObject(type) {
    if (!type) { return false; }
    if (typeof type === 'string') {
      var lower = type.toLowerCase();
      return lower === 'videoobject' || lower === 'https://schema.org/videoobject' || lower === 'http://schema.org/videoobject';
    }
    if (Array.isArray(type)) {
      for (var i = 0; i < type.length; i++) {
        if (isVideoObject(type[i])) { return true; }
      }
    }
    return false;
  }

  function extractMediaUrl(val) {
    if (!val) { return ''; }
    if (typeof val === 'string') { return val; }
    if (Array.isArray(val) && val.length > 0) { return extractMediaUrl(val[0]); }
    if (typeof val === 'object') {
      return extractMediaUrl(val.url || val.contentUrl);
    }
    return '';
  }

  function extractText(val) {
    if (!val) { return ''; }
    if (typeof val === 'string') { return val; }
    if (Array.isArray(val) && val.length > 0) { return extractText(val[0]); }
    if (typeof val === 'object') {
      return extractText(val.name || val.text || val.url || '');
    }
    return '';
  }

  function inspectLdJson(root) {
    if (!root) { return; }
    var queue = [{ node: root, depth: 0 }];
    var visitedNodes = 0;
    var MAX_NODES = 200;
    var MAX_DEPTH = 8;

    while (queue.length > 0 && visitedNodes < MAX_NODES) {
      var cur = queue.shift();
      var node = cur.node;
      var depth = cur.depth;
      visitedNodes++;
      if (!node || typeof node !== 'object') { continue; }

      if (Array.isArray(node)) {
        for (var i = 0; i < node.length && i < 30; i++) {
          if (depth + 1 <= MAX_DEPTH) {
            queue.push({ node: node[i], depth: depth + 1 });
          }
        }
        continue;
      }

      if (isVideoObject(node['@type'])) {
        if (window === window.top) { setPageDuration(parseDurationValue(node.duration)); }
        var contentUrl = extractMediaUrl(node.contentUrl);
        if (contentUrl && typeof contentUrl === 'string') {
          var rawName = extractText(node.name || node.headline || node.description);
          var metaTitle = rawName ? String(rawName).replace(/[\u0000-\u001f\u007f]/g, ' ').trim().slice(0, 200) : '';
          if (!metaTitle) { metaTitle = document.title || ''; }
          var thumbUrl = extractMediaUrl(node.thumbnailUrl || node.thumbnail);
          var posterResolved = resolvePosterUrl(thumbUrl);
          var thumb = getPosterThumbnailByUrl(thumbUrl, contentUrl);
          add(contentUrl, 'metadata', metaTitle, '', thumb, posterResolved);
        }
      }

      // Check nested objects/arrays including @graph, video, article.video, etc.
      if (depth + 1 <= MAX_DEPTH) {
        if (node['@graph'] && (Array.isArray(node['@graph']) || typeof node['@graph'] === 'object')) {
          queue.push({ node: node['@graph'], depth: depth + 1 });
        }
        if (node.video && (Array.isArray(node.video) || typeof node.video === 'object')) {
          queue.push({ node: node.video, depth: depth + 1 });
        }
        for (var key in node) {
          if (Object.prototype.hasOwnProperty.call(node, key)) {
            if (key !== '@graph' && key !== 'video' && typeof node[key] === 'object' && node[key] !== null) {
              queue.push({ node: node[key], depth: depth + 1 });
            }
          }
        }
      }
    }
  }

  function scanMetadata() {
    try {
      var scripts = document.querySelectorAll('script[type="application/ld+json"]');
      for (var i = 0; i < scripts.length && i < 15; i++) {
        var el = scripts[i];
        var text = el.textContent;
        if (!text || text.length > 100000) { continue; }
        if (text.indexOf('VideoObject') === -1 && text.indexOf('videoobject') === -1) { continue; }
        try {
          var parsed = parsedScriptCache.get(el);
          if (!parsed || parsed.rawText !== text) {
            parsed = { rawText: text, json: JSON.parse(text) };
            parsedScriptCache.set(el, parsed);
          }
          inspectLdJson(parsed.json);
        } catch (e) {}
      }
    } catch (e) {}
  }

  function inspectFrameHtmlHlsResource(rawUrl, lazyTitle) {
    if (location.protocol !== 'https:' || location.hostname.toLowerCase() !== 'p.nnvivi.site') { return; }
    var u;
    try {
      u = new URL(rawUrl);
      if (u.protocol !== 'https:' || u.hostname.toLowerCase() !== 'k.vdnext.com') { return; }
      if (u.port || u.username || u.password) { return; }
      if (!/\.html$/i.test(u.pathname)) { return; }
    } catch (e) {
      return;
    }

    var targetUrl = u.href;
    if (inflightHlsCount >= MAX_INFLIGHT_HLS || inFlightHlsMasters[targetUrl]) { return; }
    if (attemptedHlsMasters[targetUrl] || attemptedHlsMasterCount >= MAX_HLS_MASTER_REQUESTS) { return; }

    attemptedHlsMasters[targetUrl] = true;
    attemptedHlsMasterCount++;

    var currentGen = pageResetGeneration;
    var currentPageHref = location.href;
    inFlightHlsMasters[targetUrl] = true;
    inflightHlsCount++;

    var controller = null;
    var timeoutId = null;
    if (typeof AbortController !== 'undefined') {
      controller = new AbortController();
      timeoutId = setTimeout(function () {
        try { controller.abort(); } catch (e) {}
      }, 5000);
    }

    var fetchOpt = {
      credentials: 'omit',
      referrerPolicy: 'no-referrer',
      redirect: 'error',
      mode: 'cors',
      signal: controller ? controller.signal : undefined
    };

    fetch(targetUrl, fetchOpt).then(function (resp) {
      if (!resp.ok) { throw new Error('Not ok'); }
      var ctype = (resp.headers.get('content-type') || '').toLowerCase();
      if (ctype.indexOf('application/vnd.apple.mpegurl') === -1 && ctype.indexOf('application/x-mpegurl') === -1) {
        throw new Error('Not HLS MIME');
      }
      var clenStr = resp.headers.get('content-length');
      if (clenStr) {
        var clen = parseInt(clenStr, 10);
        if (clen > 262144) { throw new Error('Playlist too large'); }
      }
      if (!resp.body || typeof resp.body.getReader !== 'function') {
        return resp.text().then(function (txt) {
          if (txt.length > 262144) { throw new Error('Text too large'); }
          return txt;
        });
      }
      var reader = resp.body.getReader();
      var receivedBytes = 0;
      var decoder = new TextDecoder();
      var resultText = '';
      function readChunk() {
        return reader.read().then(function (res) {
          if (res.done) { return resultText; }
          var val = res.value;
          receivedBytes += val.length;
          if (receivedBytes > 262144) {
            try { reader.cancel(); } catch (e) {}
            throw new Error('Bytes exceeded 262144');
          }
          resultText += decoder.decode(val, { stream: true });
          return readChunk();
        });
      }
      return readChunk();
    }).then(function (manifestText) {
      if (timeoutId) { clearTimeout(timeoutId); }
      delete inFlightHlsMasters[targetUrl];
      inflightHlsCount = Math.max(0, inflightHlsCount - 1);
      if (pageResetGeneration !== currentGen || location.href !== currentPageHref) { return; }
      if (typeof manifestText === 'string' && manifestText.replace(/^\uFEFF/, '').trimStart().indexOf('#EXTM3U') === 0) {
        add(targetUrl, 'resource', lazyTitle, 'application/vnd.apple.mpegurl', null);
        send(false);
      }
    }).catch(function () {
      if (timeoutId) { clearTimeout(timeoutId); }
      delete inFlightHlsMasters[targetUrl];
      inflightHlsCount = Math.max(0, inflightHlsCount - 1);
    });
  }

  function addEntries(list) {
    // The page title is read at most once per batch, and only when an entry actually becomes a candidate.
    var cached = null;
    var lazyTitle = function () { if (cached === null) { cached = label(null); } return cached; };
    for (var i = 0; i < list.length && i < 500; i++) {
      var e = list[i];
      if (e && typeof e.name === 'string') {
        // The browser itself labels extensionless media requests made by a <video> element: treat as a video file hint.
        add(e.name, 'resource', lazyTitle, e.initiatorType === 'video' ? 'video/*' : '', null);
        inspectFrameHtmlHlsResource(e.name, lazyTitle);
      }
    }
  }

  function scanResources() {
    try {
      var list = performance.getEntriesByType('resource');
      // Only entries added since the last scan (local buffer read, no network); first 500 as before.
      var from = list.length >= resSeen ? resSeen : 0;
      resSeen = Math.min(list.length, 500);
      if (from < 500) { addEntries(list.slice(from, 500)); }
    } catch (e) {}
  }

  function send(force) {
    if (!dirty && !force) { return; }
    dirty = false;
    try {
      var sanitizedItems = items.slice(0, MAX_ITEMS).map(function (it) {
        var match = it.url ? matchedLinkImages[it.url] : null;
        var finalThumb = it.thumbnail || (match ? match.thumb : null);
        var sourceDesc = null;
        var matchedElId = it.domId || null;
        var canHighlight = false;

        if (it.source === 'element') {
          sourceDesc = it.preview ? '관련 영상 미리보기로 보임 (음소거·반복 재생 <video>)' : '페이지 영상 플레이어 (<video>)';
          matchedElId = it.domId;
          canHighlight = !!it.domId;
        } else if (match) {
          var altLabel = match.alt ? ('"' + match.alt + '"') : '이미지 링크';
          sourceDesc = '페이지 연결 이미지: ' + altLabel;
          matchedElId = match.domId;
          canHighlight = !!match.domId;
        } else {
          var uHost = '';
          try { uHost = new URL(it.url).host; } catch (e) {}
          sourceDesc = '페이지가 불러온 영상 · 원본 이미지 미확인' + (uHost ? (' (' + uHost + ')') : '');
          canHighlight = false;
        }

        return {
          url: it.url,
          kind: it.kind,
          source: it.source,
          title: it.title,
          thumbnail: finalThumb,
          domId: it.domId || null,
          reportedWidth: it.reportedWidth || null,
          reportedHeight: it.reportedHeight || null,
          masterURL: it.masterURL || null,
          isMaster: !!it.isMaster,
          variantHeights: it.variantHeights || null,
          sizeBytes: it.sizeBytes || null,
          sourceDescription: sourceDesc,
          matchedElementId: matchedElId,
          matchedImageAlt: match ? match.alt : null,
          canHighlightOnPage: canHighlight,
          preview: !!it.preview,
          durationSec: (it.url && urlDuration[it.url]) ? urlDuration[it.url] : null
        };
      });
      handler.postMessage({ v: 1, type: 'media', top: window === window.top, items: sanitizedItems, pageDurationSec: pageDuration || null });
    } catch (e) {}
  }

  // Page-level hints beyond <video>: direct links to video files, loose <source>/<link preload> tags and
  // og:video meta tags. Reported as low-priority 'metadata' hints and only with a recognisable media extension.
  var pageHintsSeen = {};
  function scanPageHints() {
    try {
      var urls = [];
      var links = document.getElementsByTagName('a');
      for (var i = 0; i < links.length && i < 300; i++) {
        var h = links[i].getAttribute('href');
        if (h) { urls.push(h); }
      }
      var srcs = document.querySelectorAll('source[src], source[data-src], link[rel="preload"][as="video"], link[rel="preload"][as="fetch"], meta[property^="og:video"], meta[name="twitter:player:stream"]');
      for (var j = 0; j < srcs.length && j < 60; j++) {
        var n = srcs[j];
        if (n.tagName === 'SOURCE' && n.parentNode && n.parentNode.tagName === 'AUDIO') { continue; }
        var v = n.tagName === 'META' ? n.getAttribute('content') : (n.getAttribute('src') || n.getAttribute('data-src') || n.getAttribute('href'));
        if (v) { urls.push(v); }
      }
      for (var k = 0; k < urls.length; k++) {
        var raw = urls[k];
        if (typeof raw !== 'string' || pageHintsSeen[raw]) { continue; }
        pageHintsSeen[raw] = 1;
        var nu = normalizeUrlForMatch(raw);
        if (!nu) { continue; }
        var path = new URL(nu).pathname;
        if (!(FILE_RE.test(path) || HLS_RE.test(path) || DASH_RE.test(path))) { continue; }
        add(nu, 'metadata', function () { return label(null); }, '', null, null, null, null, parseQualityFromLabel(nu));
      }
    } catch (e) {}
  }

  function scan(force) {
    // Same-document (SPA) page change: the old page's addresses no longer apply.
    if (window === window.top && location.href !== lastHref) {
      lastHref = location.href;
      reset();
    }
    scanElements();
    scanLinkImages();
    scanResources();
    scanMetadata();
    scanDeclaredDuration();
    scanPageHints();
    send(force);
  }

  function reset() {
    seen = {};
    items = [];
    urlDuration = {};
    pageDuration = 0;
    matchedLinkImages = {};
    elementSiblingUrls = {};
    resSeen = 0;
    dirty = true;
    pageResetGeneration++;
    attemptedPosters = {};
    attemptedPosterCount = 0;
    hlsMasterVariants = {};
    hlsVariantToMaster = {};
    hlsMasterFlags = {};
    hlsMasterHeights = {};
    hlsVariantHeights = {};
    attemptedSizeProbes = {};
    sizeProbeQueue = [];
    sizeProbeCount = 0;
    inflightSizeProbes = 0;
    attemptedHlsMasters = {};
    attemptedHlsMasterCount = 0;
    inFlightHlsMasters = {};
    inflightHlsCount = 0;
  }

  // Short, finite rescan burst after player readiness events / manual refresh: local DOM + resource-buffer reads only.
  // Players often attach their source a moment after the first event; this shortens the wait without long polling.
  var BURST_MS = [250, 600, 1200, 2000, 3500, 5500, 8000, 12000];
  var burstTimers = [];
  var burstAt = 0;
  function stopBurst() {
    for (var i = 0; i < burstTimers.length; i++) { clearTimeout(burstTimers[i]); }
    burstTimers = [];
  }
  function burst(force) {
    var now = Date.now();
    if (!force && now - burstAt < 1000) { return; }
    burstAt = now;
    stopBurst();
    BURST_MS.forEach(function (ms) {
      burstTimers.push(setTimeout(function () { scan(false); }, ms));
    });
  }

  // Called by the app's "다시 찾기" (same isolated world only).
  window.__hdScan = function () { reset(); scan(true); burst(true); };

  var pending = null;
  function schedule() {
    if (pending) { return; }
    pending = setTimeout(function () { pending = null; scan(false); }, 300);
  }

  try {
    new MutationObserver(schedule).observe(document, { childList: true, subtree: true, attributes: true,
                                                       attributeFilter: ['src', 'poster'] });
  } catch (e) {}
  try {
    new PerformanceObserver(function (list) { addEntries(list.getEntries()); send(false); })
      .observe({ type: 'resource', buffered: true });
  } catch (e) {}
  ['play', 'playing', 'loadedmetadata', 'durationchange', 'loadstart', 'canplay'].forEach(function (name) {
    document.addEventListener(name, function () { schedule(); burst(false); }, true);
  });
  window.addEventListener('pageshow', function () { reset(); scan(true); burst(true); });
  window.addEventListener('pagehide', stopBurst);
  ['popstate', 'hashchange'].forEach(function (name) {
    window.addEventListener(name, function () { scan(false); burst(true); });
  });
  document.addEventListener('visibilitychange', function () {
    if (document.hidden) { stopBurst(); } else { burst(false); }
  });
  document.addEventListener('DOMContentLoaded', function () { scan(false); burst(false); });

  // Reduced safety heartbeat for players that attach sources without any event we see (e.g. inside shadow DOM):
  // every 4 s, at most 30 times (2 min), skipped while hidden. Events and bursts above carry the normal updates.
  var timer = setInterval(function () {
    ticks += 1;
    if (!document.hidden) { scan(false); }
    if (ticks >= 30) { clearInterval(timer); }
  }, 4000);

  // Highlight DOM element safely on page without triggering links, form changes or global modifications
  window.__hdHighlightElement = function (targetDomId) {
    if (!targetDomId || typeof targetDomId !== 'string') { return false; }
    // Clean identifier to alphanumeric/underscore/hyphen only
    if (!/^[a-zA-Z0-9_\-]+$/.test(targetDomId)) { return false; }

    function findInTree(root) {
      if (!root) { return null; }
      var el = root.__hdDomId === targetDomId ? root : null;
      if (el) { return el; }
      var all = root.querySelectorAll ? root.querySelectorAll('*') : [];
      for (var i = 0; i < all.length; i++) {
        if (all[i].__hdDomId === targetDomId) {
          return all[i];
        }
        if (all[i].shadowRoot) {
          var found = findInTree(all[i].shadowRoot);
          if (found) { return found; }
        }
      }
      return null;
    }

    var el = findInTree(document.documentElement);
    if (!el) { return false; }

    try {
      el.scrollIntoView({ behavior: 'smooth', block: 'center', inline: 'center' });
    } catch (e) {
      try { el.scrollIntoView(); } catch (e2) {}
    }

    try {
      var prevOutline = el.style.outline;
      var prevBoxShadow = el.style.boxShadow;
      var prevTransition = el.style.transition;
      el.style.outline = '4px solid #ff5722';
      el.style.boxShadow = '0 0 16px rgba(255, 87, 34, 0.8)';
      el.style.transition = 'outline 0.3s ease, box-shadow 0.3s ease';

      setTimeout(function () {
        try {
          el.style.outline = prevOutline;
          el.style.boxShadow = prevBoxShadow;
          el.style.transition = prevTransition;
        } catch (err) {}
      }, 2500);
      return true;
    } catch (e) {
      return false;
    }
  };

  scan(false);
  burst(false);
})();

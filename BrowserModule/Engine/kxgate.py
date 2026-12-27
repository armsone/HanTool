#!/usr/bin/env python3
"""kxgate — yaskorea 계열 KX 보호 게이트의 비브라우저 다운로드 보조 모듈.

게이트 페이지 → 중계 플레이어(data-video-url + data-protected-source="1") → ykm.js의 매핑
(/media/ 경로 앞 32자리 키 → 32자리 16진 영상 ID) → 매체 호스트의 KX 봉투(ECDH + AES-256-GCM)
→ 세그먼트 AES-256-CBC 복호화 → TS 이어붙이기 → ffmpeg 조립 순으로 동작한다.
어느 단계든 실패하면 None을 돌려주고 기존 분석·다운로드 경로를 그대로 탔다.

증명 근거(2026-12 비브라우저 검증): /tmp/relay-test/pipeline-test.py, verify-kx.py, gate-v5-live.js
"""
import base64
import html as html_mod
import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from urllib.parse import quote, urlparse

try:
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    from cryptography.hazmat.primitives.kdf.hkdf import HKDF
    from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
    from curl_cffi import requests
    _DEPS_OK = True
    _DEP_ERROR = None
except Exception as _e:  # frozen engine must still import this module
    _DEPS_OK = False
    _DEP_ERROR = str(_e)

EXTRACTOR = "KxGate"
_UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
       "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
_WORKERS = 6


# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

def _origin(url):
    p = urlparse(url)
    return f"{p.scheme}://{p.netloc}" if p.scheme and p.netloc else None


def _tool(name, override=None):
    if override:
        return override
    found = shutil.which(name)
    if found:
        return found
    fallback = f"/opt/homebrew/bin/{name}"
    return fallback if os.path.exists(fallback) else name


def _b64d(value):
    return base64.b64decode(value)


def _is_challenge(page):
    """페이지가 '확인 중' 쿠키 통과 화면인지 본다."""
    return "/drm-key" in page and "vfy=" in page


def _get_page(url, html_text=None, timeout=30):
    """게이트 페이지를 평문 요청으로 내려받는다.

    사이트에 '확인 중' 화면이 걸려 있으면 /drm-key 에서 값을 받아 vfy 쿠키를 심고
    한 번 더 요청한다. 이미 내려받은 페이지가 주어지면 그대로 쓰고, 통과 화면이면
    새로 받는다.
    """
    page = html_text
    if page and not _is_challenge(page):
        return page
    if not _DEPS_OK:
        return None
    try:
        s = requests.Session(impersonate="chrome")
        headers = {"User-Agent": _UA}
        r = s.get(url, headers=headers, timeout=timeout)
        if r.status_code != 200 or not r.text:
            return None
        page = r.text
        if _is_challenge(page):
            p = urlparse(url)
            base = f"{p.scheme}://{p.netloc}"
            k = s.get(base + "/drm-key?issue=1",
                      headers={"User-Agent": _UA, "X-Requested-With": "XMLHttpRequest"},
                      timeout=timeout)
            v = k.text.strip() if k.status_code == 200 else ""
            if not re.match(r"^[a-f0-9]{32}\.[a-f0-9]{16}$", v):
                v = os.urandom(16).hex()
            s.cookies.set("vfy", v, domain=p.hostname, path="/")
            r = s.get(url, headers=headers, timeout=timeout)
            if r.status_code != 200 or not r.text:
                return None
            page = r.text
        return None if _is_challenge(page) else page
    except Exception:
        return None


def _ffprobe_media(path, ffprobe=None, timeout=120):
    """ffprobe JSON으로 코덱·크기·길이를 읽는다. 실패하면 None."""
    try:
        p = subprocess.run(
            [_tool("ffprobe", ffprobe), "-v", "error",
             "-show_entries", "format=duration:stream=codec_name,codec_type,width,height",
             "-of", "json", path],
            capture_output=True, text=True, timeout=timeout)
    except Exception:
        return None
    if p.returncode != 0 or not p.stdout.strip():
        return None
    try:
        data = json.loads(p.stdout)
    except ValueError:
        return None
    video = audio = None
    for stream in data.get("streams") or []:
        ctype = stream.get("codec_type")
        if ctype == "video" and video is None:
            video = stream
        elif ctype == "audio" and audio is None:
            audio = stream
    duration = None
    try:
        duration = float((data.get("format") or {}).get("duration"))
    except (TypeError, ValueError):
        duration = None
    return {
        "vcodec": (video or {}).get("codec_name"),
        "acodec": (audio or {}).get("codec_name"),
        "width": (video or {}).get("width"),
        "height": (video or {}).get("height"),
        "duration": duration if duration and duration > 0 else None,
    }


# ---------------------------------------------------------------------------
# Gate detection: relay player + ykm.js mapping + media host
# ---------------------------------------------------------------------------

def _parse_ykm(src, timeout=30):
    """ykm.js에서 매체 호스트(D)와 매핑(M: 32자리 키 → 32자리 16진 VID)을 뽑는다."""
    try:
        r = requests.get(src, headers={"User-Agent": _UA}, timeout=timeout, impersonate="chrome")
        if r.status_code != 200 or not r.text:
            return None
        text = r.text
    except Exception:
        return None
    m = re.search(r'var\s+D\s*=\s*"([^"]+)"', text)
    if not m:
        return None
    host = m.group(1).strip()
    if not host:
        return None
    at = text.find("M={")
    mapping = text[at:] if at >= 0 else text
    pairs = dict(re.findall(r'"?([A-Za-z0-9_-]{32})"?\s*:\s*"?([0-9a-fA-F]{32})"?', mapping))
    return {"host": host, "map": pairs} if pairs else None


def detect_gate(url, html_text=None, timeout=30):
    """게이트 페이지가 이 보조 모듈 대상인지 확인하고 VID·매체 호스트를 확정한다.

    성공 시 {"vid", "host", "title"} 사전을, 아니면 None을 돌려준다.
    """
    if not _DEPS_OK:
        return None
    page = _get_page(url, html_text, timeout)
    if not page:
        return None
    origin = _origin(url)
    if not origin:
        return None

    # 플레이어 블록: 중계(/media/ + data-protected-source="1") 형식과
    # data-video-url에 32자리 vid가 직접 박힌 형식(보호 출처 0)을 함께 인정한다.
    relay = None
    direct_vid = None
    for m in re.finditer(r'data-video-url="([^"]+)"', page):
        value = m.group(1)
        if "/media/" in value:
            relay = value
            break
        if direct_vid is None:
            dm = re.search(r'/([0-9A-Fa-f]{32})/items1\.(?:m3u8|shtml)$', value)
            if dm:
                direct_vid = dm.group(1).upper()
    relay_key = None
    if relay:
        if not re.search(r'data-protected-source\s*=\s*"1"', page):
            return None
        km = re.search(r'/media/([A-Za-z0-9_-]{32})', relay)
        if not km:
            return None
        relay_key = km.group(1)
    elif not direct_vid:
        return None

    # 매체 호스트·매핑은 페이지가 참조하는 ykm.js 절대 주소에서 얻는다.
    host = None
    vid = direct_vid
    sm = re.search(r'<script[^>]+src="(https?://[^"]*ykm\.js[^"]*)"', page)
    if sm:
        ykm = _parse_ykm(sm.group(1), timeout)
        if ykm:
            host = ykm["host"]
            if relay_key and not vid:
                vid = ykm["map"].get(relay_key)
    if not vid:
        # 폴백: 페이지 본문에 매체 호스트+32자리 16진 경로가 직접 박혀 있는 경우.
        pat = (rf'{re.escape(host)}/([0-9A-Fa-f]{{32}})/items1\.(?:m3u8|shtml)' if host
               else r'/([0-9A-Fa-f]{32})/items1\.(?:m3u8|shtml)')
        fm = re.search(pat, page)
        if fm:
            vid = fm.group(1).upper()
    if not host:
        pm = re.search(r'<link[^>]+rel="preconnect"[^>]+href="(https?://[^"/]+)', page)
        if pm:
            host = pm.group(1)
    if not vid or not host:
        return None

    tm = re.search(r"<title[^>]*>(.*?)</title>", page, re.S | re.I)
    title = html_mod.unescape(tm.group(1)).strip() if tm else ""
    title = re.sub(r"\s+", " ", title)
    return {"vid": vid.upper(), "host": host, "title": title or None}


# ---------------------------------------------------------------------------
# KX envelope: ECDH P-256 → HKDF-SHA256 → AES-256-GCM
# ---------------------------------------------------------------------------

def _envelope(host, page_url, vid, timeout=30):
    """KX 봉투를 열어 복호화된 항목(m, k)과 원본 응답(토큰 g 포함)을 함께 돌려준다."""
    origin = _origin(page_url)
    if not origin:
        return None
    priv = ec.generate_private_key(ec.SECP256R1())
    pub = priv.public_key().public_bytes(Encoding.X962, PublicFormat.UncompressedPoint)
    body = json.dumps({"i": [vid], "p": base64.b64encode(pub).decode()})
    r = requests.post(f"https://{host}/__kx/", data=body,
                      headers={"Origin": origin, "Referer": origin + "/",
                               "Content-Type": "text/plain"},
                      impersonate="chrome", timeout=timeout)
    if r.status_code != 200:
        return None
    j = r.json()
    spub = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), _b64d(j["s"]))
    shared = priv.exchange(ec.ECDH(), spub)
    key = HKDF(algorithm=hashes.SHA256(), length=32, salt=_b64d(j["a"]),
               info=b"ykk3|batch").derive(shared)
    plain = AESGCM(key).decrypt(_b64d(j["n"]), _b64d(j["c"]), vid.encode())
    items = (json.loads(plain).get("items") or {})
    item = items.get(vid)
    if not item or not item.get("m"):
        return None
    return {"item": item, "raw": j}


def _parse_manifest(manifest):
    segs, key_uris = [], []
    iv_fixed, seq_start = None, 0
    duration = 0.0
    for line in manifest.splitlines():
        line = line.strip()
        if not line:
            continue
        if line.startswith("#EXT-X-KEY"):
            m = re.search(r"IV=0x([0-9a-fA-F]{32})", line)
            if m:
                iv_fixed = bytes.fromhex(m.group(1))
            u = re.search(r'URI="([^"]+)"', line)
            if u:
                key_uris.append(u.group(1))
        elif line.startswith("#EXT-X-MEDIA-SEQUENCE:"):
            try:
                seq_start = int(line.split(":")[1])
            except ValueError:
                pass
        elif line.startswith("#EXTINF"):
            m = re.match(r"#EXTINF:([\d.]+)", line)
            if m:
                try:
                    duration += float(m.group(1))
                except ValueError:
                    pass
        elif not line.startswith("#"):
            segs.append(line)
    if not segs:
        return None
    return {"segs": segs, "iv_fixed": iv_fixed, "seq_start": seq_start,
            "key_uris": key_uris, "duration": duration or None}


def _tokens(raw, vid):
    """원본 응답 j.g에서 403 폴백용 세그먼트 토큰을 만든다."""
    g = raw.get("g") or {}
    tok = {}
    if g.get("v") and g.get("ts"):
        for bucket, value in (g["v"].get(vid) or {}).items():
            tok[bucket] = f"verify={g['ts']}-{quote(value)}"
    return tok


# ---------------------------------------------------------------------------
# Full context resolution
# ---------------------------------------------------------------------------

def _resolve(url, html_text=None, timeout=30):
    """게이트 감지 → 봉투 → 매니페스트까지 한 번에 확정. 실패 시 None."""
    gate = detect_gate(url, html_text, timeout)
    if not gate:
        return None
    env = _envelope(gate["host"], url, gate["vid"], timeout)
    if not env:
        return None
    man = _parse_manifest(env["item"]["m"])
    if not man:
        return None
    segkey = None
    if env["item"].get("k"):
        try:
            segkey = _b64d(env["item"]["k"])
        except Exception:
            segkey = None
        if segkey is not None and len(segkey) != 16:
            segkey = None
    origin = _origin(url)
    return {
        "vid": gate["vid"], "host": gate["host"], "title": gate["title"],
        "hdrs": {"Origin": origin, "Referer": origin + "/"},
        "manifest": man, "segkey": segkey,
        "tokens": _tokens(env["raw"], gate["vid"]),
    }


# ---------------------------------------------------------------------------
# Segment download / decryption
# ---------------------------------------------------------------------------

_local = threading.local()


def _session():
    s = getattr(_local, "s", None)
    if s is None:
        s = _local.s = requests.Session(impersonate="chrome")
    return s


def _segment_url(ctx, name):
    return name if name.startswith("http") else f"https://{ctx['host']}/{ctx['vid']}/{name}"


def _fetch_segment(ctx, name, timeout=60):
    url = _segment_url(ctx, name)
    last = "?"
    for attempt in range(3):
        try:
            r = _session().get(url, headers=ctx["hdrs"], timeout=timeout)
            if r.status_code == 200 and r.content:
                return r.content
            last = r.status_code
            if r.status_code == 403:
                m = re.search(r"/([0-9a-f]{16})_\d+\.jpg$", url)
                if m and m.group(1) in ctx["tokens"]:
                    r = _session().get(url + "?" + ctx["tokens"][m.group(1)],
                                       headers=ctx["hdrs"], timeout=timeout)
                    if r.status_code == 200 and r.content:
                        return r.content
                    last = f"tok:{r.status_code}"
        except Exception as e:
            last = type(e).__name__
        time.sleep(0.5 * (attempt + 1))
    raise RuntimeError(f"{url} 실패 {last}")


def _decrypt_segment(ctx, index, data):
    if not ctx["segkey"]:
        return data
    man = ctx["manifest"]
    iv = man["iv_fixed"] or (man["seq_start"] + index).to_bytes(16, "big")
    dec = Cipher(algorithms.AES(ctx["segkey"]), modes.CBC(iv)).decryptor()
    return dec.update(data) + dec.finalize()


# ---------------------------------------------------------------------------
# Public API: 분석 정보 / 전체 다운로드
# ---------------------------------------------------------------------------

def gate_info(url, html_text=None, ffprobe=None, timeout=30):
    """게이트 주소를 yt-dlp 스타일 단일 형식 정보로 바꾼다. 대상이 아니거나 실패하면 None.

    형식 ID는 "0" 하나, 코덱·크기는 첫 세그먼트를 실제로 내려받아 ffprobe로 확인한 값이다.
    """
    if not _DEPS_OK:
        return None
    try:
        ctx = _resolve(url, html_text, timeout)
        if not ctx:
            return None
        seg0 = _fetch_segment(ctx, ctx["manifest"]["segs"][0], timeout)
        plain = _decrypt_segment(ctx, 0, seg0)
        if plain[:1] != b"\x47":
            return None
        fd, ts_path = tempfile.mkstemp(suffix=".ts")
        try:
            with os.fdopen(fd, "wb") as fh:
                fh.write(plain)
            probed = _ffprobe_media(ts_path, ffprobe)
        finally:
            try:
                os.unlink(ts_path)
            except OSError:
                pass
        if not probed or not probed.get("vcodec"):
            return None
        man = ctx["manifest"]
        return {
            "id": ctx["vid"],
            "extractor": EXTRACTOR,
            "extractor_key": EXTRACTOR,
            "title": ctx["title"] or f"kxgate {ctx['vid'][:8]}",
            "duration": man["duration"] or probed.get("duration"),
            "ext": "mp4",
            "format_id": "0",
            "protocol": "https",
            "url": _segment_url(ctx, man["segs"][0]),
            "vcodec": probed["vcodec"],
            "acodec": probed.get("acodec") or "aac",
            "width": probed.get("width"),
            "height": probed.get("height"),
            "_kx_ctx": ctx,
        }
    except Exception:
        return None


def gate_download(url, out_path, ffmpeg=None, ffprobe=None, progress=None, timeout=30):
    """게이트 영상의 전 세그먼트를 내려받아 하나의 mp4로 조립한다.

    성공 시 {"filepath","size","duration","width","height","vcodec","acodec","segments"}를,
    대상이 아니거나 실패하면 None을 돌려준다. progress(done, total, done_bytes)로 진행을 알린다.
    """
    if not _DEPS_OK:
        return None
    ctx = _resolve(url, timeout=timeout)
    if not ctx:
        return None
    man = ctx["manifest"]
    segs = man["segs"]
    results = [None] * len(segs)
    errors = []

    def work(index):
        return index, _decrypt_segment(ctx, index, _fetch_segment(ctx, segs[index]))

    done = 0
    done_bytes = 0
    with ThreadPoolExecutor(max_workers=_WORKERS) as ex:
        futures = [ex.submit(work, i) for i in range(len(segs))]
        for fut in as_completed(futures):
            try:
                index, out = fut.result()
                results[index] = out
            except Exception as e:
                errors.append(str(e))
            else:
                done_bytes += len(out)
            done += 1
            if progress:
                try:
                    progress(done, len(segs), done_bytes)
                except Exception:
                    pass

    missing = sum(1 for r in results if r is None)
    bad_sync = sum(1 for r in results if r is not None and r[:1] != b"\x47")
    if missing or errors or bad_sync:
        detail = f"누락 {missing}, 실패 {len(errors)}, 비정상 {bad_sync}"
        if errors:
            detail += f" 예시: {errors[0][:120]}"
        raise RuntimeError(f"KX 세그먼트 전송 실패: {detail}")

    out_dir = os.path.dirname(out_path) or "."
    fd, ts_path = tempfile.mkstemp(prefix=".kxgate-", suffix=".ts", dir=out_dir)
    try:
        with os.fdopen(fd, "wb") as fh:
            for out in results:
                fh.write(out)
        p = subprocess.run(
            [_tool("ffmpeg", ffmpeg), "-y", "-f", "mpegts", "-i", ts_path,
             "-c", "copy", "-bsf:a", "aac_adtstoasc", out_path],
            capture_output=True, text=True, timeout=1800)
        if p.returncode != 0:
            raise RuntimeError(f"ffmpeg 조립 실패: {(p.stderr or '')[-200:]}")
        probed = _ffprobe_media(out_path, ffprobe)
    finally:
        try:
            os.unlink(ts_path)
        except OSError:
            pass

    return {
        "filepath": out_path,
        "size": os.path.getsize(out_path),
        "duration": (probed or {}).get("duration") or man["duration"],
        "width": (probed or {}).get("width"),
        "height": (probed or {}).get("height"),
        "vcodec": (probed or {}).get("vcodec"),
        "acodec": (probed or {}).get("acodec"),
        "segments": len(segs),
    }


if __name__ == "__main__":
    import sys
    if len(sys.argv) < 2:
        print("사용법: python3 kxgate.py <게이트 주소> [출력 디렉터리]")
        raise SystemExit(2)
    page_url = sys.argv[1]
    out_dir = sys.argv[2] if len(sys.argv) > 2 else tempfile.gettempdir()
    info = gate_info(page_url)
    print(json.dumps({k: v for k, v in (info or {}).items() if k != "_kx_ctx"},
                     ensure_ascii=False, indent=2, default=str))
    if not info:
        raise SystemExit(1)
    target = os.path.join(out_dir, f"{info['title'][:80]}.mp4")

    def _progress(done, total, done_bytes):
        if done % 50 == 0 or done == total:
            print(f"진행 {done}/{total} ({done_bytes / 1048576:.1f}MiB)", flush=True)

    stats = gate_download(page_url, target, progress=_progress)
    print(json.dumps(stats, ensure_ascii=False, indent=2, default=str))
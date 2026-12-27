#!/bin/zsh
# Argless stage: loads the Exa API key from the local CodexPass register into process memory only,
# delivers it to HanTool's existing "웹 검색 (Exa)" SecureField via the documented
# `agent-desktop type --stdin` path (no argv, value redacted in results), then presses the
# section's own 저장 button. Prints only booleans/counts; never the key, its prefix, or length.
# Precondition: HanTool settings is already showing the Exa section.
set -euo pipefail
umask 077
exec /usr/bin/python3 -I - <<'PY'
import json, re, subprocess
REG = "/Users/armsone/CodexPass.TXT"
AD = "/opt/homebrew/bin/agent-desktop"
APP = "한툴"
FIELD_LABEL = "개인 Exa API 키"
EXA = re.compile(r"(?i)(?<![a-z])exa(?![a-z])")
out = {}

def records(text):
    recs = []
    for m in re.finditer(r"--- credential ---\n(.*?)--- end ---", text, re.S):
        recs.append(dict(re.findall(r"^([a-z_]+): (.*)$", m.group(1), re.M)))
    for m in re.finditer(r"===== CREDENTIAL \d+ =====\n(.*?)===== END CREDENTIAL =====", text, re.S):
        body = m.group(1)
        f = dict(re.findall(r"^([a-z_]+): (.*)$", body.split("ACTUAL VALUE")[0], re.M))
        v = re.search(r"<<<BEGIN ACTUAL VALUE>>>\n(.*?)\n<<<END ACTUAL VALUE>>>", body, re.S)
        f["value"] = v.group(1) if v else ""
        recs.append(f)
    return recs

def ad(*args, stdin=None):
    p = subprocess.run([AD, *args], input=stdin, capture_output=True, text=True)
    try:
        return p.returncode, json.loads(p.stdout or "{}")
    except ValueError:
        return p.returncode, {}

def done():
    print(json.dumps(out))
    raise SystemExit(0)

with open(REG, encoding="utf-8") as f:
    exa = [r for r in records(f.read()) if any(EXA.search(r.get(k, "")) for k in ("project", "kind", "name", "service"))]
values = {r.get("value", "").strip() for r in exa if r.get("value", "").strip()}
values = {v for v in values if not re.search(r"\s", v)}
out["exa_key_found"] = len(values) >= 1
out["exa_key_unique"] = len(values) == 1
del exa
if len(values) != 1:
    done()
key = values.pop()

# Fresh HanTool-only lookup of the SecureField; refuse anything not reported as secure.
rc, res = ad("find", "--app", APP, "--name", FIELD_LABEL, "--role", "textfield", "--limit", "0")
fields = [m for m in (res.get("data") or {}).get("matches", []) if m.get("ref_id")]
out["field_found_unique"] = rc == 0 and len(fields) == 1
if not out["field_found_unique"]:
    done()
out["field_is_secure"] = "secure" in (fields[0].get("states") or [])
if not out["field_is_secure"]:
    done()

rc, res = ad("type", fields[0]["ref_id"], "--stdin", "--headed", stdin=key)
del key
out["type_ok"] = rc == 0 and bool(res.get("ok"))
out["type_delivery"] = ((res.get("data") or {}).get("disposition") or {}).get("delivery")
# Fixed-code diagnostics only: never the error message, inputs, or raw payload.
def first(obj, name):
    if isinstance(obj, dict):
        if name in obj:
            return obj[name]
        obj = list(obj.values())
    if isinstance(obj, list):
        for v in obj:
            r = first(v, name)
            if r is not None:
                return r
    return None
def code(v):
    return v if isinstance(v, str) and re.fullmatch(r"[A-Za-z0-9_.:-]{1,64}", v) else None
err = res.get("error") if isinstance(res.get("error"), dict) else {}
out["type_error_code"] = code(err.get("code"))
out["type_error_reason"] = code(err.get("reason") or err.get("category") or first(err, "reason"))
pds = first(res, "physical_delivery_started")
out["type_physical_delivery_started"] = pds if isinstance(pds, bool) else None
if not out["type_ok"]:
    done()

rc, res = ad("find", "--app", APP, "--name", "저장", "--role", "button", "--exact", "--limit", "0")
saves = [m for m in (res.get("data") or {}).get("matches", []) if m.get("ref_id") and "disabled" not in (m.get("states") or [])]
out["save_button_found_unique_enabled"] = rc == 0 and len(saves) == 1
if not out["save_button_found_unique_enabled"]:
    done()
rc, res = ad("click", saves[0]["ref_id"])
out["save_click_ok"] = rc == 0 and bool(res.get("ok"))

rc, res = ad("find", "--app", APP, "--text", "개인 API 키 사용 중", "--count")
out["ui_status_personal_key_in_use"] = rc == 0 and ((res.get("data") or {}).get("count") or 0) >= 1
rc, res = ad("find", "--app", APP, "--text", "API 키 저장에 실패했습니다", "--count")
out["ui_save_error_shown"] = rc == 0 and ((res.get("data") or {}).get("count") or 0) >= 1
done()
PY

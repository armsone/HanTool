#!/bin/zsh
# Argless check: reports only booleans/counts about Exa records in the local CodexPass register.
# Never prints secret values, prefixes, lengths, or full records.
set -euo pipefail
umask 077
exec /usr/bin/python3 -I - <<'PY'
import os, re, stat, json
REG = "/Users/armsone/CodexPass.TXT"
EXA = re.compile(r"(?i)(?<![a-z])exa(?![a-z])")

def records(text):
    out = []
    for m in re.finditer(r"--- credential ---\n(.*?)--- end ---", text, re.S):
        body = m.group(1)
        fields = dict(re.findall(r"^([a-z_]+): (.*)$", body, re.M))
        out.append(fields)
    for m in re.finditer(r"===== CREDENTIAL \d+ =====\n(.*?)===== END CREDENTIAL =====", text, re.S):
        body = m.group(1)
        fields = dict(re.findall(r"^([a-z_]+): (.*)$", body.split("ACTUAL VALUE")[0], re.M))
        v = re.search(r"<<<BEGIN ACTUAL VALUE>>>\n(.*?)\n<<<END ACTUAL VALUE>>>", body, re.S)
        fields["value"] = v.group(1) if v else ""
        out.append(fields)
    return out

result = {"register_exists": os.path.exists(REG)}
if result["register_exists"]:
    st = os.stat(REG)
    result["register_mode_0600"] = stat.S_IMODE(st.st_mode) == 0o600
    with open(REG, encoding="utf-8") as f:
        recs = records(f.read())
    exa = [r for r in recs if any(EXA.search(r.get(k, "")) for k in ("project", "kind", "name", "service"))]
    values = {r.get("value", "").strip() for r in exa if r.get("value", "").strip()}
    usable = {v for v in values if "\n" not in v and "\r" not in v and " " not in v}
    result.update({
        "exa_record_count": len(exa),
        "exa_distinct_value_count": len(values),
        "exa_single_line_value_count": len(usable),
    })
    del recs, exa, values, usable
import subprocess
# App store presence: same service/account as SAWExaCredentialStore; no -w/-g, so no secret data is returned.
r = subprocess.run(["/usr/bin/security", "find-generic-password", "-s", "com.hanstree.HttpsDown.saw-exa", "-a", "api-key"],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
result["app_keychain_item_present"] = r.returncode == 0
# UI: Exa card only. Snapshot is parsed in memory, never printed.
LABEL = "개인 Exa API 키 (선택 사항)"
s = subprocess.run(["/opt/homebrew/bin/agent-desktop", "snapshot", "--app", "한툴", "--max-depth", "40"],
                   capture_output=True, text=True)
ui = {"snapshot_ok": s.returncode == 0}
def walk(n, acc):
    if isinstance(n, dict):
        acc.append(n)
        for v in n.values(): walk(v, acc)
    elif isinstance(n, list):
        for v in n: walk(v, acc)
    return acc
try:
    nodes = walk(json.loads(s.stdout), [])
    names = lambda n: " ".join(str(n.get(k, "")) for k in ("name", "label", "title", "description", "placeholder"))
    fld = [n for n in nodes if LABEL in names(n)]
    ui["exa_field_found"] = bool(fld)
    if fld:
        f = fld[0]
        role = str(f.get("role", "")) + " " + str(f.get("subrole", ""))
        ui["exa_field_secure"] = "secure" in role.lower() or "secure" in json.dumps(f.get("states", "")).lower()
        val = str(f.get("value", "") or "")
        ui["exa_field_value_empty"] = val == ""
        ui["exa_field_value_bullets_only"] = bool(val) and set(val) <= {"•", "●", "*"}
        ui["exa_field_clear_exposure"] = bool(val) and not ui["exa_field_value_bullets_only"]
    alltext = [names(n) + " " + str(n.get("value", "")) for n in nodes]
    ui["exa_status_personal_key_in_use"] = any("개인 API 키 사용 중" in t for t in alltext)
    ui["exa_status_free_mode"] = any("기본 검색 (무료 모드)" in t for t in alltext)
    ui["exa_status_unknown"] = any("설정확인필요" in t for t in alltext)
    ui["exa_card_present"] = any("웹 검색 (Exa)" in t for t in alltext)
    ui["save_error_shown"] = any("API 키 저장에 실패했습니다." in t for t in alltext)
except Exception as e:
    ui["parse_error"] = type(e).__name__
result["ui"] = ui
print(json.dumps(result, ensure_ascii=False))
PY

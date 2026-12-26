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
print(json.dumps(result))
PY

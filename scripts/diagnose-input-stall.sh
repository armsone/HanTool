#!/bin/bash
set -u

umask 077

INFO_PLIST="/Applications/HanTool.app/Contents/Info.plist"

base_tmp="${TMPDIR:-/tmp}"
out_dir="$(mktemp -d "${base_tmp%/}/hantool-input-stall.XXXXXX")" || {
  echo "Failed to create output directory under ${base_tmp}" >&2
  exit 1
}
chmod 700 "$out_dir"
report_file="${out_dir}/report.txt"
sample_raw="${out_dir}/sample.raw.txt"
trap 'rm -f "$sample_raw"' EXIT

capture_time="$(date '+%Y-%m-%dT%H:%M:%S%z')"

app_version="unavailable"
app_build="unavailable"
if [ -r "$INFO_PLIST" ] && [ -x /usr/libexec/PlistBuddy ]; then
  v="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST" 2>/dev/null || true)"
  b="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$INFO_PLIST" 2>/dev/null || true)"
  [ -n "$v" ] && app_version="$v"
  [ -n "$b" ] && app_build="$b"
fi

pid="$(pgrep -f "^/Applications/HanTool\.app/Contents/MacOS/HanTool([[:space:]]|$)" 2>/dev/null | head -n 1 || true)"

{
  echo "HanTool Input Stall Diagnostic Report"
  echo "Capture Time: ${capture_time}"
  echo "App Version: ${app_version}"
  echo "App Build: ${app_build}"
  echo ""

  if [ -n "$pid" ]; then
    echo "Process Status: running (PID ${pid})"
    echo ""
    echo "=== Call Graph ==="
    if [ -x /usr/bin/sample ] && /usr/bin/sample "$pid" 1 10 -file "$sample_raw" >/dev/null 2>&1; then
      call_graph="$(awk '
        /^Call graph:/ { in_cg=1 }
        in_cg && (/^Sort by top of stack/ || /^Binary Images:/ || /^Total number in stack/) { in_cg=0; exit }
        in_cg { print }
      ' "$sample_raw")"
      if [ -n "$call_graph" ]; then
        printf '%s\n' "$call_graph"
      else
        echo "unavailable (Call graph section not found in sample output)"
      fi
    else
      echo "unavailable (sample command failed or /usr/bin/sample missing)"
    fi
    rm -f "$sample_raw"
  else
    echo "Process Status: not running"
    echo ""
    echo "=== Call Graph ==="
    echo "unavailable (process not running)"
  fi

  echo ""
  echo "=== EventTap Disabled Warning Timestamps (last 30m) ==="
  if [ -x /usr/bin/log ]; then
    if log_out="$(/usr/bin/log show --last 30m --predicate 'subsystem == "com.local.screentranslator" AND category == "EventTap" AND eventMessage BEGINSWITH "Event tap disabled by system"' --style syslog 2>/dev/null)"; then
      timestamps="$(printf '%s\n' "$log_out" | awk '/^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]/ {print $1, $2}' || true)"
      if [ -n "$timestamps" ]; then
        printf '%s\n' "$timestamps"
      else
        echo "none found"
      fi
    else
      echo "unavailable (log show failed)"
    fi
  else
    echo "unavailable (/usr/bin/log missing)"
  fi
} > "$report_file"

chmod 600 "$report_file"
echo "$report_file"

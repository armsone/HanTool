#!/bin/zsh
# 자체 픽스처 서버만 재시작: python http.server 8766, 디렉터리 ~/.hantool-provider-verify. UI/앱 종료/소스 변경 없음.
set -u
FX=/Users/armsone/.hantool-provider-verify
CK=/Users/armsone/git/HanTool/output/meta-copilot-src-20261114/write-control
PIDF="$CK/textocr/server-new.pid"
/bin/mkdir -p "$CK/textocr"
busy=$(/usr/sbin/lsof -nP -iTCP:8766 -sTCP:LISTEN -t 2>/dev/null)
if [[ -n "$busy" ]]; then
  echo "PORT_8766_BUSY pid=$busy cmd=$(/bin/ps -o command= -p $busy 2>/dev/null)"
  exit 1
fi
PY=/usr/bin/python3
[[ -x /opt/homebrew/bin/python3 ]] && PY=/opt/homebrew/bin/python3
cd "$FX" || exit 2
/usr/bin/nohup "$PY" -m http.server 8766 --bind 127.0.0.1 --directory "$FX" >> "$FX/server.log" 2>&1 &
pid=$!
echo $pid > "$PIDF"
/bin/sleep 1
echo "STARTED pid=$pid cmd=$(/bin/ps -o command= -p $pid 2>/dev/null)"
echo "LISTEN $(/usr/sbin/lsof -nP -iTCP:8766 -sTCP:LISTEN -t 2>/dev/null)"
echo "CWD $(/usr/sbin/lsof -a -p $pid -d cwd -Fn 2>/dev/null | /usr/bin/grep '^n')"

#!/bin/zsh
# 일회용: log-start.sh 가 띄운 자체 log stream 만 종료 (인자 확인 후). 앱은 건드리지 않음.
set -u
CK=/Users/armsone/git/HanTool/output/meta-copilot-src-20261114/preclick-checkpoint
[ -e "$CK/log-stream.pid" ] || { echo "NO_OWN_STREAM"; exit 0; }
read LP P <"$CK/log-stream.pid"
A=$(/bin/ps -o args= -p "$LP" 2>/dev/null)
if [[ "$A" == /usr/bin/log\ stream*"processIdentifier == $P"* ]]; then
  /bin/kill -TERM "$LP"; /bin/sleep 1
  /bin/kill -0 "$LP" 2>/dev/null && echo "STILL_RUNNING $LP" || echo "STOPPED $LP"
else
  echo "NOT_OWN_OR_GONE $LP"
fi
/bin/rm -f "$CK/log-stream.pid"

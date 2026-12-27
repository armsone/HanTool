#!/bin/zsh
# Stop only the owned fixture server: PID recorded by textocr-restart.sh, python http.server on port 8766.
pid=$(/bin/cat /Users/armsone/git/HanTool/output/meta-copilot-src-20261114/write-control/textocr/server-new.pid 2>/dev/null)
[[ "$pid" == <-> ]] || { echo "no recorded PID"; exit 0; }
cmd=$(/bin/ps -o command= -p $pid 2>/dev/null)
if [[ -z "$cmd" ]]; then
  echo "PID $pid not running"
  exit 0
fi
echo "PID $pid command: $cmd"
if [[ "$cmd" == *[Pp]ython* && "$cmd" == *http.server\ 8766* && "$cmd" == *.hantool-provider-verify* ]]; then
  /bin/kill -TERM $pid && echo "TERM sent to $pid"
else
  echo "identity mismatch; not stopping"
  exit 1
fi

#!/bin/zsh
# 일회용: 현재 HanTool PID 의 AssistantDiag(default/notice) 로그만 자체 파일로 수집. 최대 45분 뒤 자체 종료(상한).
# usage: log-start.sh   (현재 실행 중인 /Applications/HanTool.app 메인 실행 파일 PID 가 정확히 1개이고 이전 PID 82850 이 아닐 때만)
set -u
CK=/Users/armsone/git/HanTool/output/meta-copilot-src-20261114/write-control
P=$(/bin/ps -axo pid=,comm= | /usr/bin/awk '$2=="/Applications/HanTool.app/Contents/MacOS/HanTool" {print $1}')
[[ "$P" == <-> ]] || { echo "BAD_PID $P"; exit 2; }
[ "$P" != 82850 ] || { echo "OLD_PID_STILL $P"; exit 2; }
COMM=$(/bin/ps -o comm= -p "$P")
[[ "$COMM" == /Applications/HanTool.app/Contents/MacOS/* ]] || { echo "NOT_HANTOOL_MAIN $COMM"; exit 2; }
[ -e "$CK/log-stream.pid" ] && { echo "ALREADY_RUNNING $(<"$CK/log-stream.pid")"; exit 3; }
PRED="subsystem == \"com.local.screentranslator\" AND category == \"AssistantDiag\" AND processIdentifier == $P"
/usr/bin/nohup /usr/bin/log stream --level default --predicate "$PRED" >>"$CK/runtime-diag.log" 2>&1 &
LP=$!
echo "$LP $P" >"$CK/log-stream.pid"
# 상한: 45분 뒤 같은 인자를 가진 우리 log 프로세스일 때만 종료
( /bin/sleep 2700; A=$(/bin/ps -o args= -p $LP 2>/dev/null); [[ "$A" == *"processIdentifier == $P"* ]] && /bin/kill -TERM $LP ) >/dev/null 2>&1 &
/bin/sleep 1
echo "LOG_STREAM_PID $LP APP_PID $P"
/bin/ps -o pid=,args= -p $LP

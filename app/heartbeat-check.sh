#!/bin/sh
# liveness probe 용. 마지막으로 추론에 성공한 뒤 MAX_AGE 초가 넘었으면 실패한다.
MAX_AGE="${MAX_AGE:-10}"
FILE="${HEARTBEAT_FILE:-/tmp/heartbeat}"
[ -f "$FILE" ] || { echo "heartbeat 파일이 없다"; exit 1; }
now=$(date +%s)
last=$(cut -d. -f1 "$FILE")
age=$((now - last))
[ "$age" -le "$MAX_AGE" ] || { echo "마지막 성공이 ${age}초 전이다 (허용 ${MAX_AGE}초)"; exit 1; }

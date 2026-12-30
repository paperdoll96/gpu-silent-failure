#!/usr/bin/env bash
# 커널 로그에서 NVIDIA Xid 오류를 읽고, 그 오류를 낸 프로세스가 속한 파드를 찾아 조치한다.
#   XID_SOURCE  읽을 곳. 기본은 커널 로그(/dev/kmsg). 파일 경로를 주면 그 파일을 따라 읽는다(시험용).
#   ACTION      delete(기본) 또는 log. log 면 찾기만 하고 지우지 않는다.
#   HOST_PROC   호스트의 /proc 이 보이는 경로. DaemonSet 에서 hostPID 를 쓰면 /proc 그대로다.
set -uo pipefail
XID_SOURCE="${XID_SOURCE:-kmsg}"
ACTION="${ACTION:-delete}"
HOST_PROC="${HOST_PROC:-/proc}"

# "NVRM: Xid (PCI:0000:01:00): 13, pid=4321, name=python3, ..." 에서 Xid 번호와 pid 를 꺼낸다.
parse_xid() {
  local line="$1"
  [[ "$line" =~ NVRM:\ Xid\ \([^\)]*\):\ ([0-9]+),\ pid=\'?([0-9]+) ]] || return 1
  echo "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
}

# pid 의 cgroup 경로에서 파드 UID 를 꺼낸다. systemd 드라이버는 UID 의 '-' 를 '_' 로 바꿔 쓴다.
pod_uid_of_pid() {
  local cg
  cg=$(cat "$HOST_PROC/$1/cgroup" 2>/dev/null) || return 1
  [[ "$cg" =~ pod([0-9a-f]{8}[-_][0-9a-f]{4}[-_][0-9a-f]{4}[-_][0-9a-f]{4}[-_][0-9a-f]{12}) ]] || return 1
  echo "${BASH_REMATCH[1]//_/-}"
}

handle() {
  local xid="$1" pid="$2" uid ref ns name
  if ! uid=$(pod_uid_of_pid "$pid"); then
    echo "Xid $xid pid=$pid: 파드에 속한 프로세스가 아니거나 이미 끝났다"
    return
  fi
  ref=$(kubectl get pods -A -o jsonpath="{range .items[?(@.metadata.uid=='$uid')]}{.metadata.namespace} {.metadata.name}{end}")
  if [[ -z "$ref" ]]; then
    echo "Xid $xid pid=$pid: UID $uid 인 파드를 찾지 못했다"
    return
  fi
  read -r ns name <<<"$ref"
  echo "Xid $xid pid=$pid → 파드 $ns/$name"
  if [[ "$ACTION" == "delete" ]]; then
    kubectl -n "$ns" delete pod "$name" --wait=false
  fi
}

# /dev/kmsg 는 열 때마다 버퍼에 남은 옛 기록부터 준다. 그대로 두면 감시기가 재시작할 때마다
# 지난 Xid 를 다시 처리한다. 1초 동안 새 줄이 없을 때까지 읽어서 버린 뒤부터 처리한다.
# (기록의 시각을 /proc/uptime 과 비교하는 방법은 쓰지 않는다. 두 시계가 어긋나 있어서 22일 켜 둔 서버에서
#  2분 전 기록이 걸러지지 않았다.)
# 줄 형식: "우선순위,순번,시각,플래그;메시지"
read_kmsg() {
  local line
  exec 3</dev/kmsg
  while IFS= read -r -t 1 -u 3 line; do :; done
  while true; do
    if IFS= read -r -u 3 line; then
      echo "${line#*;}"
    else
      sleep 0.2   # 버퍼가 덮어써지면 read 가 한 번 실패하고 다음 기록부터 이어진다
    fi
  done
}

# 직접 실행했을 때만 로그를 따라 읽는다. source 로 불러 함수만 시험할 수 있다.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  echo "xid-watch 시작: source=$XID_SOURCE action=$ACTION"
  if [[ "$XID_SOURCE" == "kmsg" ]]; then read_kmsg; else tail -n 0 -F "$XID_SOURCE"; fi |
  while IFS= read -r line; do
    [[ "$line" == *"NVRM: Xid"* ]] && echo "커널 로그: $line"
    if parsed=$(parse_xid "$line"); then
      # shellcheck disable=SC2086
      handle $parsed
    fi
  done
fi

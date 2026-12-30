#!/usr/bin/env bash
# xid-watch.sh 의 파싱 함수 시험. GPU 없이 돌아간다.
set -uo pipefail
source "$(dirname "$0")/xid-watch.sh"
fail=0
check() {  # 기대값, 실제값, 설명
  if [[ "$1" == "$2" ]]; then echo "ok   $3"; else echo "FAIL $3: 기대 '$1', 실제 '$2'"; fail=1; fi
}

check "13 4321" "$(parse_xid "[ 812.5] NVRM: Xid (PCI:0000:01:00): 13, pid=4321, name=python3, Graphics SM Warp Exception on (GPU 0, 0, 0)")" "Xid 13"
check "31 77"   "$(parse_xid "NVRM: Xid (PCI:0000:65:00): 31, pid=77, name=worker, Ch 00000008, intr 10000000. MMU Fault")" "Xid 31"
check "43 9"    "$(parse_xid "NVRM: Xid (PCI:0000:01:00): 43, pid='9', name=python")" "따옴표 붙은 pid"
check ""        "$(parse_xid "NVRM: Xid (PCI:0000:01:00): 79, pid='<unknown>', name=<unknown>, GPU has fallen off the bus.")" "pid 를 모르는 Xid 는 건너뛴다"
check ""        "$(parse_xid "usb 1-1: new high-speed USB device")" "관계없는 줄"

tmp=$(mktemp -d); mkdir -p "$tmp/100" "$tmp/200" "$tmp/300"
echo "0::/kubepods.slice/kubepods-burstable.slice/kubepods-burstable-pod1f0c5b7e_3a4d_4e2f_9c1b_0a1b2c3d4e5f.slice/cri-containerd-abc.scope" > "$tmp/100/cgroup"
echo "0::/kubepods/besteffort/pod1f0c5b7e-3a4d-4e2f-9c1b-0a1b2c3d4e5f/abc" > "$tmp/200/cgroup"
echo "0::/system.slice/sshd.service" > "$tmp/300/cgroup"
HOST_PROC="$tmp"
check "1f0c5b7e-3a4d-4e2f-9c1b-0a1b2c3d4e5f" "$(pod_uid_of_pid 100)" "systemd 드라이버 cgroup 경로"
check "1f0c5b7e-3a4d-4e2f-9c1b-0a1b2c3d4e5f" "$(pod_uid_of_pid 200)" "cgroupfs 드라이버 cgroup 경로"
check "" "$(pod_uid_of_pid 300)" "파드가 아닌 프로세스"
check "" "$(pod_uid_of_pid 999)" "없는 pid"
rm -rf "$tmp"
exit $fail

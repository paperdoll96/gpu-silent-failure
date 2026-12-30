#!/usr/bin/env bash
# 세 가지 실험을 차례로 돌린다. kubectl 이 되는 곳에서 실행한다. NS 로 네임스페이스를 바꿀 수 있다.
set -uo pipefail
cd "$(dirname "$0")/.."
NS="${NS:-lab}"
k() { kubectl -n "$NS" "$@"; }
say() { printf '\n== %s\n' "$*"; }
stats() { k exec "deploy/$1" -- python3 -c 'import urllib.request as u;print(u.urlopen("http://localhost:8080/stats").read().decode())' 2>&1; }
health() { k exec "deploy/$1" -- python3 -c 'import urllib.request as u;r=u.urlopen("http://localhost:8080/healthz");print(r.status, r.read().decode())' 2>&1; }
pods() { k get pods -l "app=$1" --no-headers -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,READY:.status.containerStatuses[0].ready,RESTARTS:.status.containerStatuses[0].restartCount; }
break_it() { k exec "deploy/$1" -- kill -USR1 1; }
watcher_log() { k logs ds/xid-watcher --since="$1" | grep -v "시작" | cut -c1-230; }

k delete deploy worker-naive worker-heartbeat --ignore-not-found --wait=true >/dev/null
k create configmap worker-app --from-file=app/ --dry-run=client -o yaml | k apply -f - >/dev/null
k create configmap xid-watcher --from-file=watcher/xid-watch.sh --dry-run=client -o yaml | k apply -f - >/dev/null
k apply -f manifests/gpu-claim.yaml -f manifests/xid-watcher.yaml >/dev/null
k set env ds/xid-watcher ACTION=log >/dev/null; k rollout status ds/xid-watcher --timeout=120s >/dev/null

echo "##### 실험 1. /healthz 만 보는 liveness probe (감시기는 기록만 한다)"
k apply -f manifests/worker-naive.yaml >/dev/null
k rollout status deploy/worker-naive --timeout=300s >/dev/null; sleep 10
say "고장 전"; pods worker-naive; stats worker-naive
say "GPU 오류를 낸다 (SIGUSR1 → 잘못된 주소에 쓰는 커널)"; break_it worker-naive
sleep 60
say "60초 뒤"; pods worker-naive; printf '/healthz → '; health worker-naive; stats worker-naive
say "감시기가 커널 로그에서 본 것"; watcher_log 90s

echo; echo "##### 실험 2. 마지막 추론 성공 시각을 보는 liveness probe"
k apply -f manifests/worker-heartbeat.yaml >/dev/null
k rollout status deploy/worker-heartbeat --timeout=300s >/dev/null; sleep 12
say "고장 전"; pods worker-heartbeat; stats worker-heartbeat
say "GPU 오류를 낸다"; t0=$(date +%s.%N); break_it worker-heartbeat
for _ in $(seq 1 240); do
  r=$(k get pods -l app=worker-heartbeat -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}' 2>/dev/null)
  [[ "${r:-0}" -ge 1 ]] && break; sleep 0.25
done
printf '오류부터 컨테이너 재시작까지 %.1f초\n' "$(echo "$(date +%s.%N) - $t0" | bc)"
sleep 15
say "재시작 뒤"; pods worker-heartbeat; stats worker-heartbeat
k get events --field-selector reason=Unhealthy -o custom-columns=MSG:.message --no-headers | grep heartbeat -i | tail -1 | cut -c1-200
k delete deploy worker-heartbeat --wait=true >/dev/null

echo; echo "##### 실험 3. 감시기가 Xid 를 보고 파드를 지운다 (probe 는 /healthz 그대로)"
k delete deploy worker-naive --wait=true >/dev/null
k set env ds/xid-watcher ACTION=delete >/dev/null; k rollout status ds/xid-watcher --timeout=120s >/dev/null
k apply -f manifests/worker-naive.yaml >/dev/null
k rollout status deploy/worker-naive --timeout=300s >/dev/null; sleep 10
old=$(k get pods -l app=worker-naive -o jsonpath='{.items[0].metadata.name}')
say "고장 전"; pods worker-naive; stats worker-naive
say "GPU 오류를 낸다"; t0=$(date +%s.%N); break_it worker-naive
for _ in $(seq 1 240); do
  [[ -n "$(k get pod "$old" -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null)" ]] || ! k get pod "$old" >/dev/null 2>&1 && break; sleep 0.25
done
printf '오류부터 파드 삭제 요청까지 %.1f초\n' "$(echo "$(date +%s.%N) - $t0" | bc)"
for _ in $(seq 1 240); do
  new=$(k get pods -l app=worker-naive --field-selector=status.phase=Running -o jsonpath='{.items[?(@.status.containerStatuses[0].ready==true)].metadata.name}' 2>/dev/null)
  [[ -n "$new" && "$new" != *"$old"* ]] && break; sleep 0.25
done
printf '오류부터 새 파드 Ready 까지 %.1f초\n' "$(echo "$(date +%s.%N) - $t0" | bc)"
sleep 8
say "새 파드"; pods worker-naive; stats worker-naive
say "감시기 로그"; watcher_log 60s
k set env ds/xid-watcher ACTION=log >/dev/null

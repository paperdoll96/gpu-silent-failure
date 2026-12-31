# gpu-silent-failure

GPU 오류가 난 뒤 파드는 `Running`인데 추론은 전부 실패하는 상황을 실제 GPU에서 만들어 보고, 쿠버네티스가 그것을 알아채게 하는 두 가지 방법을 비교한 기록입니다.

현장에서 추론 파드가 `Running`으로 보이는데 결과가 나오지 않는 일을 겪었습니다. 원인을 좁혀 보려고, 같은 종류의 상황을 개인 환경에서 작은 워커로 다시 만들었습니다.

## 결과

RTX A5000 한 장, 쿠버네티스 v1.35에서 각 실험을 두 번씩 돌렸습니다. 전체 출력은 [`docs/results/run.txt`](docs/results/run.txt)에 있습니다.

| 구성 | GPU 오류 뒤 파드 상태 | 추론 | 복구까지 |
|---|---|---|---|
| `/healthz`만 보는 liveness probe | `Running`, 재시작 0회, `/healthz` 200 | 60초 동안 120번 시도해 **전부 실패** | 복구 안 됨 |
| 마지막 추론 성공 시각을 보는 probe | 컨테이너 재시작 1회 | 재시작 뒤 정상 | 약 19초 (19.1, 19.2) |
| 커널 로그의 Xid를 읽는 감시기 | 파드 삭제 뒤 새 파드 | 새 파드에서 정상 | 삭제 요청까지 0.5~0.9초, 새 파드 Ready까지 약 3초 |

첫 줄이 문제 상황입니다. 프로세스는 살아 있고 HTTP에도 답하지만, CUDA 호출은 매번 같은 오류를 돌려줍니다.

```
cudaErrorIllegalAddress: an illegal memory access was encountered
```

같은 순간 커널 로그에는 이렇게 찍힙니다.

```
NVRM: Xid (PCI:0000:17:00): 31, pid=2255187, name=python3, ... MMU Fault: ... FAULT_PDE ACCESS_TYPE_VIRT_WRITE
```

## 한눈에 보기

```mermaid
flowchart TB
  W["워커 프로세스<br/>CUDA 컨텍스트가 망가짐"] -- "Xid 31, pid" --> K["커널 로그 /dev/kmsg"]
  W -- "추론 실패, heartbeat 파일이 멈춤" --> H["heartbeat 파일"]
  subgraph M1["방법 1. probe"]
    P["kubelet liveness probe<br/>마지막 성공이 10초 넘었는가"] --> R1["컨테이너 재시작<br/>약 19초"]
  end
  subgraph M2["방법 2. 감시기 (노드마다 하나)"]
    X1["Xid 줄에서 pid 를 꺼냄"] --> X2["/proc/pid/cgroup 에서<br/>파드 UID 를 꺼냄"] --> X3["그 파드를 삭제"] --> R2["새 파드 Ready<br/>약 3초"]
  end
  H --> P
  K --> X1
```

## 어떻게 오류를 냈는가

워커(`app/worker.py`)는 0.5초마다 GPU에서 행렬 곱을 한 번 하고, 성공하면 heartbeat 파일에 시각을 적습니다. `SIGUSR1`을 받으면 매핑되지 않은 주소에 쓰는 CUDA 커널을 한 번 실행합니다. 그 뒤로 이 프로세스의 CUDA 컨텍스트는 못 쓰게 되고, 프로세스를 다시 띄워야 돌아옵니다.

## 방법 1. 일을 하고 있는지를 묻는 probe

`/healthz`는 "프로세스가 떠 있는가"만 답합니다. probe를 "마지막으로 추론에 성공한 지 10초가 넘었는가"로 바꿉니다(`app/heartbeat-check.sh`, `manifests/worker-heartbeat.yaml`).

19초는 설정에서 나온 값입니다. 허용 시간 10초에 probe 주기 5초, 실패 2번을 더한 것과 맞습니다. 값을 줄이면 빨라지지만, 추론이 잠깐 밀렸을 때도 재시작됩니다.

## 방법 2. 커널 로그를 읽는 감시기

`watcher/xid-watch.sh`는 노드마다 하나씩 떠서 다음 순서로 움직입니다.

1. `/dev/kmsg`에서 `NVRM: Xid` 줄을 읽어 Xid 번호와 pid를 꺼냅니다.
2. `/proc/<pid>/cgroup` 경로에서 파드 UID를 꺼냅니다.
3. 그 UID의 파드를 찾아 지웁니다. `ACTION=log`면 기록만 합니다.

앱을 고치지 않아도 되고 1초 안에 반응합니다. 대신 호스트의 `/proc`과 커널 로그를 봐야 해서 `hostPID`와 `privileged`가 필요하고, 모든 네임스페이스의 파드를 지울 권한을 가집니다.

### 만들다가 걸린 것

`/dev/kmsg`는 열 때마다 버퍼에 남은 옛 기록부터 돌려줍니다. 처음에는 기록의 시각을 `/proc/uptime`과 비교해 시작 전 기록을 버렸는데, 22일 켜 둔 서버에서 2분 전 Xid가 걸러지지 않고 다시 처리됐습니다. 두 시계가 그만큼 어긋나 있었던 것으로 보입니다. 시각 비교를 버리고, 시작할 때 1초 동안 새 줄이 없을 때까지 읽어서 버리는 방식으로 바꿨습니다.

## 한계

- **오류는 일부러 낸 한 종류(Xid 31)입니다.** 현장에서 나는 오류가 모두 이런 식으로 남는지는 확인하지 않았습니다. GPU가 버스에서 떨어지는 Xid 79처럼 pid가 없는 오류는 감시기가 건너뜁니다.
- **장비 한 대, 두 번씩 돌린 값입니다.** RTX A5000, 드라이버 580.196.07, Ubuntu 24.04, NVIDIA DRA 드라이버로 GPU를 붙인 클러스터입니다.
- **워커는 실제 추론 서버가 아닙니다.** 행렬 곱을 반복하는 60줄짜리 프로그램입니다. 실제 서버는 오류를 받고 스스로 죽게 만들 수도 있고, 그러면 probe 없이도 재시작됩니다.
- **감시기는 파드를 지웁니다.** Deployment 같은 관리 주체가 없는 파드는 지워진 채로 끝납니다.

## 직접 해 보기

NVIDIA DRA 드라이버가 설치된 클러스터와 GPU 한 장이 필요합니다. 실험은 그 GPU에서 오류를 내므로 다른 일이 돌고 있지 않은 GPU에서 하세요.

```bash
kubectl create namespace lab
./scripts/run.sh          # 세 실험을 차례로 돌린다. 약 4분.
bash watcher/test-parse.sh   # 감시기의 파싱만 시험한다. GPU 없이 된다.
```

## 실험한 버전

Kubernetes v1.35.2, 드라이버 580.196.07, `cupy/cupy:v13.4.1`, `alpine/k8s:1.35.0` (2026-12-30)

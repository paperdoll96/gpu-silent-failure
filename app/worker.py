"""추론 워커 흉내. 일정 간격으로 GPU 연산을 한 번 하고, 성공하면 heartbeat 파일을 갱신한다.

/healthz 는 일부러 프로세스가 살아 있기만 하면 200 을 돌려준다. 흔한 구현이고, 이 저장소가 보여 주려는 문제다.
/stats 는 성공·실패 횟수와 마지막 성공 시각을 돌려준다.
SIGUSR1 을 받으면 잘못된 주소에 쓰는 CUDA 커널을 돌려 실제로 GPU 오류를 낸다.
"""
import json
import os
import signal
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

INTERVAL = float(os.environ.get("INTERVAL", "0.5"))
HEARTBEAT = os.environ.get("HEARTBEAT_FILE", "/tmp/heartbeat")

state = {"ok": 0, "fail": 0, "last_ok": 0.0, "last_error": "", "broken": False}

import cupy as cp

_a = cp.random.rand(512, 512, dtype=cp.float32)
_bad = cp.RawKernel(
    r"""
    extern "C" __global__ void bad() {
        volatile int *p = (int *)0x10;   // 매핑되지 않은 주소
        *p = 1;
    }""",
    "bad",
)


def infer():
    cp.matmul(_a, _a).sum().get()   # .get() 으로 결과를 받아야 오류가 드러난다


def break_it():
    _bad((1,), (1,), ())
    cp.cuda.Stream.null.synchronize()


def on_usr1(*_):
    try:
        break_it()
    except Exception as e:  # 고장 내는 호출 자체가 오류를 던질 수 있다
        state["last_error"] = f"break: {e}"[:200]
    state["broken"] = True


def loop():
    while True:
        try:
            infer()
            state["ok"] += 1
            state["last_ok"] = time.time()
            with open(HEARTBEAT, "w") as f:
                f.write(str(state["last_ok"]))
        except Exception as e:
            state["fail"] += 1
            state["last_error"] = str(e)[:200]
        time.sleep(INTERVAL)


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"ok" if self.path == "/healthz" else json.dumps(state).encode()
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    signal.signal(signal.SIGUSR1, on_usr1)
    threading.Thread(target=loop, daemon=True).start()
    print(f"worker started pid={os.getpid()}", flush=True)
    HTTPServer(("0.0.0.0", 8080), Handler).serve_forever()

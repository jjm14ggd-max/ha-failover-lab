# promote 5초 꼬리 — 원자료와 재확인

## 1. 관측

`async-wan-drop` 조건(편도 20ms 릴레이 + 크래시 순간 릴레이 SIGKILL)에서 11회 실행 중 **1회** promote가 5.1초로 늘었다.

| 항목 | 값 |
|---|---:|
| RTO | 5165.2 ms |
| 검지 | 14.0 ms |
| **promote** | **5119.3 ms** |
| 재연결 | 30.7 ms |
| 유실 커밋 | 21 / 10,776 |
| flush gap (크래시 직전) | 26,952 bytes |
| 부하 조건 | 워커 4 × 8초 (다른 회차는 12초) |

## 2. standby.log 증거 (2026-12-11 02:32, 측정 콘솔에서 옮김)

```
2026-12-11 02:32:48.548 KST [94] FATAL:  could not send data to WAL stream: server closed the connection unexpectedly
2026-12-11 02:32:48.548 KST [53] LOG:  invalid record length at 0/33EC908: expected at least 24, got 0
2026-12-11 02:32:48.549 KST [53] LOG:  received promote request
2026-12-11 02:32:48.549 KST [53] LOG:  waiting for WAL to become available at 0/33EC920
2026-12-11 02:32:53.549 KST [53] LOG:  redo done at 0/33EC8E0 system usage: CPU: user: 0.06 s, system: 0.05 s, elapsed: 20.37 s
2026-12-11 02:32:53.549 KST [53] LOG:  last completed transaction was at log time 2026-12-11 02:32:48.521543+09
2026-12-11 02:32:53.556 KST [53] LOG:  selected new timeline ID: 2
2026-12-11 02:32:53.630 KST [53] LOG:  archive recovery complete
2026-12-11 02:32:53.649 KST [51] LOG:  checkpoint starting: force
2026-12-11 02:32:53.650 KST [50] LOG:  database system is ready to accept connections
```

읽는 법:

1. `48.548` 마지막 레코드가 잘린 상태(`invalid record length ... got 0`)로 스트림이 끊겼다.
2. `48.549` promote 요청은 **이미 받았다**. 그런데 startup 프로세스는 곧바로 복구를 끝내지 않고 `waiting for WAL to become available at 0/33EC920`에 들어갔다.
3. `53.549` 정확히 **5.000초 뒤**에야 redo가 끝나고 timeline이 바뀌었다.

5.000초는 `wal_retrieve_retry_interval`의 기본값과 같다. 즉 **WAL 끝이 잘린 상태에서 promote가 오면, "더 받을 WAL이 없다"를 확인하는 데 그 간격만큼 기다릴 수 있다**는 것이 이 로그가 보여주는 바다. (인과를 확정하려면 `wal_retrieve_retry_interval=500ms`로 낮춰 같은 조건을 반복해 이 꼬리가 사라지는지 보면 된다 — 다음 실험 과제.)

## 3. 재확인 5회 (같은 조건, 12초 부하) — 꼬리 재현 안 됨

| 회차 | RTO ms | promote ms | 검지 ms | 재연결 ms | 유실 | 커밋 | flush gap B |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 135.5 | 113.0 | 16.5 | 2.1 | 15 | 16894 | 21152 |
| 2 | 231.4 | 215.3 | 19.3 | 2.4 | 7 | 14724 | 19328 |
| 3 | 224.9 | 211.2 | 16.2 | 1.4 | 20 | 16893 | 11096 |
| 4 | 138.8 | 110.2 | 18.8 | 12.5 | 30 | 17141 | 11984 |
| 5 | 131.5 | 112.7 | 16.4 | 7.7 | 4 | 17191 | 11552 |

→ RTO 131.5~231.4ms, 유실 4~30건. 꼬리는 드물게(11회 중 1회) 나타나는 **tail risk**로 다루는 게 맞다. 원자료: `runs.csv`(이 폴더), 각 회차 폴더.

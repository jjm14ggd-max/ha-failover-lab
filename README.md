# ha-failover-lab — PostgreSQL 16.2 스트리밍 복제 Failover 실측 랩 + RDS Multi-AZ Terraform

> 필명 `minidata` · 측정일 2026-12-11 · PostgreSQL 16.2 (Debian build) · 재현 가능한 코드 + 실측 원자료

문서에 적힌 RTO/RPO는 내 환경의 숫자가 아니다. 이 저장소는 **실제로 2노드 스트리밍 복제를 띄우고, 부하가 흐르는 중에 primary를 크래시시키고, standby를 promote해서, 앱이 다시 커밋을 받기까지의 시간과 잃은 커밋 수를 재는** 하네스다.
같은 시나리오를 23회 반복해 원자료(`results/2026-12-11/`)까지 남겼다.

```
        ┌──────────────┐   WAL stream    ┌──────────────┐
  load  │  primary     │ ───────────────▶│  standby     │   (async 또는 sync)
  4 x   │  :15432      │  replication    │  :15433      │
  INSERT│  wal_level=replica              │  hot_standby │
        └──────┬───────┘                 └──────┬───────┘
               │ ① SIGQUIT (crash)              │ ② pg_ctl promote -w
               ▼                                ▼
          죽은 primary                    새 primary (read-write)
               └──────── ③ 앱 재연결 후 첫 커밋 ───────┘
                          RTO = ① → ③
```

## 1. 무엇을 쟀나

| 지표 | 정의 | 왜 이렇게 정의했나 |
|---|---|---|
| **RTO** | 크래시 시각 → **앱이 새 primary에서 첫 커밋을 성공한 시각** | `pg_ctl promote`가 끝난 시각은 "DB가 살아났다"일 뿐 서비스 복구가 아니다 |
| 검지 | 크래시 → 앱이 받은 첫 오류 | 커넥션이 끊긴 걸 앱이 아는 시간 |
| promote | 크래시 → promote 완료 | 승격 자체의 비용 |
| 재연결 | read-write 확인 → 첫 커밋 성공 | 커넥션 재수립·재시도 간격의 비용 |
| 유실 커밋 | 클라이언트가 **커밋 성공 응답을 받은** 행 중 새 primary에 없는 행 | "커밋했다고 앱이 믿은 데이터" 기준(가장 보수적인 RPO 측정) |
| flush gap | 크래시 직전 `pg_current_wal_lsn` − standby `flush_lsn` | standby가 디스크에 못 내린 WAL 바이트 = 유실의 상한 |

유실 판정은 근사가 아니다. 각 워커는 커밋 ack를 받은 뒤 `행 id / 워커 / 커밋시각(ns) / 소요(ns)`를 자기 파일에 남기고, failover 후 새 primary의 실제 id 집합과 **차집합**을 구한다.

## 2. 실측 결과 (23회, 12초 부하, 워커 4)

| 시나리오 | n | RTO p50 (min–max) ms | 검지 p50 | promote p50 | 재연결 p50 | 유실 커밋 p50 (min–max) | 유실률 | flush gap p50 | 커밋 p50 / p95 ms | TPS p50 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `async-local` (같은 호스트) | 5 | **227.9** (149.8–256.7) | 28.3 | 212.3 | 4.3 | **3** (0–5) | 0.02% | 1.8 KB | 3.75 / 7.37 | 765 |
| `async-wan` (편도 20ms) | 5 | **152.2** (145.1–433.5) | 16.6 | 114.9 | 13.6 | **15** (4–24) | 0.09% | 20.3 KB | 3.64 / 6.99 | 847 |
| `async-wan-drop` (+전송중 WAL 폐기) | 5 | **151.5** (142.1–328.8) | 17.7 | 116.7 | 11.5 | **22** (6–25) | 0.12% | 20.8 KB | 3.56 / 7.67 | 737 |
| `sync-local` | 5 | **245.3** (142.5–428.5) | 14.0 | 213.5 | 1.1 | **0** (0–0) | 0.00% | 1.0 KB | 5.54 / 10.61 | 504 |
| `sync-wan` | 3 | **149.0** (147.8–561.8) | 19.8 | 119.1 | 12.1 | **0** (0–0) | 0.00% | 1.8 KB | **46.98** / 51.72 | **82** |

![RTO, throughput and lost commits by scenario](docs/failover-benchmark.svg)

*위 표를 원자료에서 바로 그린 그림입니다 — `scripts/plot_benchmark.py`가 `results/2026-12-11/runs.csv`를 읽어 `docs/failover-benchmark.svg`를 만듭니다. 점 하나가 실험 1회, 막대가 p50, 선이 min–max입니다. 회차별 편차(promote가 112–124ms 군과 212–245ms 군으로 갈린 것)가 점으로 드러납니다.*

합계: async 15회 / 커밋 221,212건 / 유실 171건(0.077%). sync 8회 / 커밋 66,547건 / **유실 0건**.

### 읽는 법

1. **RTO는 promote가 지배한다.** 전체 RTO 중 promote가 112–546ms로 대부분이고, 앱 재연결은 0.2–43ms다. 즉 "RTO를 줄이려면 promote를 줄여야 한다" — 커넥션 풀이나 재시도 튜닝으로 얻는 건 수십 ms뿐이다.
2. **promote 시간은 두 갈래로 갈렸다** — 112–124ms 군과 212–245ms 군(예외 313 · 546ms). 같은 스크립트·같은 데이터 볼륨인데 갈렸고, 원인은 이 실험만으로 특정하지 못했다(추정: 승격 시점에 적용해야 할 WAL 잔량과 체크포인트 상태). 재현 조건을 고정한 추가 실험이 필요한 지점이다.
   - **그리고 꼬리가 하나 있다.** 같은 조건 11회 중 1회에서 promote가 **5,119ms**였다. standby 로그는 `received promote request` → `waiting for WAL to become available at 0/33EC920` → **정확히 5.000초 뒤** `redo done` 순서였고, 이는 `wal_retrieve_retry_interval` 기본값(5s)과 일치한다. WAL 스트림 끝이 잘린 상태에서 promote가 오면 "더 받을 WAL이 없다"를 확인하는 데 그 간격이 붙을 수 있다는 뜻이다. p50이 150–245ms여도 **p99 설계에는 이 5초를 넣어야 한다**. 원자료: `results/2026-12-11/tail-check/`(재확인 5회에서는 재현되지 않았다 — tail risk로 다룬다).
3. **async 유실은 "모드"가 아니라 "크래시 순간 standby가 flush하지 못한 WAL 구간"이 결정한다.** 같은 호스트(왕복 <1ms)에서는 flush gap 0–3.8KB → 유실 0–5건. 편도 20ms 링크에서는 16–26KB → 4–25건. 커밋 레이트(≈800/s)에 RTT를 곱한 값과 같은 자릿수다. → **RPO를 RTT×TPS로 어림할 수 있다.**
4. **전송 중 바이트를 폐기하는 크래시 모델(`wan-drop`)은 결론을 바꾸지 못했다.** 이미 wal sender가 소켓에 다 넘긴 뒤였고, 유실은 standby가 flush하지 못한 구간에서 났다(6–25건). 크래시 모델을 바꿔도 자릿수는 그대로다.
5. **sync의 대가는 12.5배 지연, 1/9 처리량이다.** 편도 20ms 링크에서 커밋 p50이 3.75ms → 46.98ms, TPS 765 → 82. 유실 0건은 8회 전부였다. 즉 **"유실 0"은 공짜가 아니라 초당 커밋 수로 지불한다.**

### 커밋 한 건이 어디서 갈리나 — sync vs async

```mermaid
sequenceDiagram
    autonumber
    participant App as load_client<br/>(4 workers)
    participant P as primary :15432
    participant S as standby :15433
    Note over App,S: async — synchronous_standby_names 없음
    App->>P: COMMIT
    P->>P: WAL flush + fsync (로컬)
    P-->>App: COMMIT ok
    P-)S: WAL stream (fire-and-forget)
    Note over P,S: 여기서 SIGQUIT → S가 flush 못한 구간이 유실<br/>(같은 호스트 0~3.8KB, 편도 20ms 16~26KB)
    Note over App,S: sync — synchronous_standby_names='*', synchronous_commit=on
    App->>P: COMMIT
    P->>S: WAL 전송 + flush 요청
    S->>S: flush + fsync
    S-->>P: flush LSN 회신
    P-->>App: COMMIT ok (standby flush 이후)
    Note over P,S: 크래시해도 ack한 커밋은 S에 있다<br/>대가: RTT가 커밋 지연에 그대로 붙는다 (편도 20ms에서 p50 3.75 → 46.98ms)
```

### promote가 5.1초 멈춘 회차 — `wal_retrieve_retry_interval`

```mermaid
sequenceDiagram
    autonumber
    participant A as analyze.py
    participant S as standby (승격 대상)
    participant W as wal receiver / archive
    A->>A: SIGQUIT → primary 사망, 이 시각이 RTO의 시작
    A->>S: pg_ctl promote -w
    S->>S: received promote request
    S->>S: waiting for WAL to become available at 0/33EC920
    Note over S,W: 스트림 끝이 잘려 "더 받을 WAL"이 없음<br/>receiver는 wal_retrieve_retry_interval(기본 5s)마다 재시도
    S->>W: WAL 재요청
    W-->>S: 없음
    Note over S: 정확히 5.000초 뒤
    S->>S: redo done → read-write
    S-->>A: pg_is_in_recovery() = false (5ms 폴링)
    Note over A: 이 회차 promote 5,119ms → RTO p99 설계에 5초를 넣어야 한다<br/>같은 조건 재확인 5회에서는 재현되지 않음(tail risk)
```

11회 중 1회에서만 나온 꼬리라 본 그림(p50)에서는 빠져 있습니다. 원자료는 `results/2026-12-11/tail-check/`에 있고, 재현 조건을 고정하는 것이 §8의 다음 항목입니다.

`sync` 조건은 `synchronous_standby_names='*'`, `synchronous_commit=on`. `async` 조건은 `synchronous_standby_names` 없음 + `synchronous_commit=on`(= 로컬 fsync만 보장, 복제는 fire-and-forget).

## 3. Terraform — RDS Multi-AZ + Read Replica (약 45줄)

`terraform/rds-aurora-minimal/` 는 위 수동 랩과 **다른 종류의 이중화**를 코드로 고정한다. 리소스 3개(서브넷 그룹·파라미터 그룹·인스턴스 2개)로 정의부는 약 45줄, 주석 포함 77줄이다.

| | 이 저장소의 직접 복제 | RDS Multi-AZ | RDS Read Replica |
|---|---|---|---|
| 방식 | 물리 스트리밍 복제 | 블록(스토리지) 동기 미러 | 논리/물리 비동기 복제 |
| standby 접근 | 가능(:15433) | **불가(주소 없음)** | 가능(별도 엔드포인트) |
| failover | 내가 `pg_ctl promote` | RDS가 자동, DNS 전환 | 자동 아님(`promote-read-replica`) |
| 무엇을 재나 | RTO·유실을 내가 측정 | `aws rds failover-db-instance` 소요 | 승격 후 데이터 시점 |

```bash
cd terraform/rds-aurora-minimal
terraform fmt -check -recursive      # 통과 (clean)
terraform init -backend=false        # aws provider 5.x
terraform validate                   # Success! The configuration is valid.
terraform plan  -var 'subnet_ids=["subnet-...","subnet-..."]' -var 'security_group_ids=["sg-..."]'
terraform apply -var ...             # 비용 발생: Multi-AZ는 인스턴스 2배 + 스토리지 2배
```

- `multi_az = true` 하나로 RDS는 다른 AZ에 동기 미러를 두고, failover 시 **writer DNS만** 다른 AZ로 넘긴다. 앱은 DNS를 다시 풀어야 하고, TTL이 RTO에 들어간다.
- Read Replica는 `replicate_source_db`로 붙는 **비동기 복제본**이고 자동 승격되지 않는다. 승격은 `aws rds promote-read-replica` — 이 랩에서 `pg_ctl promote`로 한 일과 같은 수동 절차다.
- 마스터 암호는 `manage_master_user_password = true`로 Secrets Manager가 만들고 보관한다(평문 변수 없음).
- `terraform fmt`는 스타일만 바꾸고 의미는 바꾸지 않는다. `validate`는 provider 스키마와 타입 검사를 한다 — `main.tf`에서 실제로 `aws_db_instance`의 필수/오타 속성을 잡아 주는 단계라, plan 전에 반드시 통과시켜야 한다.

## 4. 실행 방법

### A. Docker (권장, 두 노드만)

```bash
docker compose up -d                      # postgres:16.2 primary + standby
pip install -r requirements.txt           # 호스트에서 부하 생성/분석(psycopg3)
LAB_MODE=docker ./scripts/test_failover.sh --mode async --link local
LAB_MODE=docker ./scripts/test_failover.sh --mode sync  --link local
docker compose down -v
```
`--link wan`/`wan-drop`은 두 노드 사이에 지연 릴레이가 들어가야 해서 native 모드에서만 동작한다.
Docker는 회차마다 스택을 새로 만든다(primary 컨테이너가 크래시 상태로 남기 때문):

```bash
docker compose down -v && docker compose up -d
LAB_MODE=docker ./scripts/test_failover.sh --mode async --link local --iter 2
```

### B. 네이티브 (실측에 쓴 방법 — PostgreSQL 16.2 바이너리 2개)

```bash
export PG_BIN=/path/to/postgresql-16/bin
./scripts/setup_cluster.sh                     # initdb → pg_basebackup -R → 스트리밍 확인
./scripts/test_failover.sh --mode async --link local --load 12 --workers 4
./scripts/teardown_cluster.sh --purge          # 다음 회차는 항상 새 클러스터로

# 시나리오 반복(회차마다 클러스터 재생성)
./scripts/run_matrix.sh async-local 5
./scripts/run_matrix.sh async-wan 5
./scripts/run_matrix.sh async-wan-drop 5
./scripts/run_matrix.sh sync-local 5
./scripts/run_matrix.sh sync-wan 3
python3 scripts/summary.py results/2026-12-11/runs.csv
```

포트·경로·암호는 모두 환경변수(`PRIMARY_PORT`, `STANDBY_PORT`, `LAB_ROOT`, `PGPASSWORD` …)로 바꿀 수 있고 기본값은 랩용이다.

### 이 숫자를 만든 환경 (PG 16.2 바이너리를 어디서 얻었나)

측정 머신에는 PostgreSQL 서버 바이너리가 없고 클라이언트만 있었기 때문에, PyPI의 `pgserver` 휠(내장 PostgreSQL **16.2**)을 풀어 `bin/` 전체를 그대로 썼다.

```bash
pip download pgserver --no-deps -d /tmp/pgs     # 또는 pip install pgserver
export PG_BIN=$(python -c "import pgserver,os;print(os.path.dirname(pgserver.__file__)+'/pginstall/bin')")
"$PG_BIN/postgres" --version                    # postgres (PostgreSQL) 16.2
```

한 가지 함정: `/etc/passwd`가 없는 컨테이너(uid에 이름이 없는 환경)에서는 `initdb`가 `could not look up effective user ID`로 죽는다. `getpwuid()`만 흉내 내는 8줄짜리 `.so`를 `LD_PRELOAD`로 물려 해결했다(테스트 환경 전용, 이 저장소 코드에는 영향 없음).

```c
struct passwd *getpwuid(uid_t uid) { (void)uid; return &fake_pw; }   /* fake_pw: pglab, 1000:1000 */
```

## 5. 크래시와 promote를 어떻게 흉내 냈나

- **크래시**: postmaster에 `SIGQUIT` 직행 = immediate shutdown(체크포인트 없음, 백엔드 즉시 종료). `pg_ctl -m immediate stop`은 종료 대기(~100ms)가 측정에 섞여서 직접 시그널을 보낸다. primary 로그에는 `received immediate shutdown request` → `database system is shut down`이 남고(체크포인트 없음), 같은 데이터 디렉터리를 다시 기동하면 `database system was not properly shut down`이 찍힌다.
- **promote**: `pg_ctl promote -w -t 60` 후 `pg_is_in_recovery() = false`를 5ms 간격으로 확인. 그 시각을 read-write 도달로 본다.
- **앱 재연결**: 워커는 첫 커넥션 오류 이후 곧바로 standby 포트로 전환하고 50ms 간격으로 재시도한다(VIP/DNS 스위치의 대체물).

## 6. 이 실험이 재지 않는 것 (한계)

1. **단일 호스트** — 두 노드가 같은 커널·같은 디스크. 실제 이중화의 네트워크·디스크 장애 특성이 빠져 있다. 링크 조건은 `wan_relay.py`(편도 20ms)로 흉내 냈지만 대역폭 제한은 없다.
2. **승격 결정 시간 0** — 이 랩은 "장애를 이미 아는" 상태에서 promote를 시작한다. 실제 운영에서는 Patroni/클러스터 매니저의 검지(ttl), DNS TTL, VIP 전환이 더해진다. **운영 RTO = 검지 + 승격 결정 + promote + 재연결**.
3. **VIP/DNS 스위치 없음** — 앱은 포트 전환으로 즉시 새 노드를 찾는다. DNS TTL 5–60초면 그만큼 RTO가 늘어난다.
4. **부하가 단순** — 트랜잭션당 INSERT 1건, 4커넥션. 커넥션 풀·배치·롱트랜잭션이 섞이면 유실 단위와 promote 시간이 달라진다.
5. **RDS/Aurora는 측정하지 않았다** — Terraform은 프로비저닝 코드이고, 관리형 failover 시간(수십 초 규모)은 이 랩의 숫자와 비교 대상이 아니다. 실제로 재려면 `aws rds failover-db-instance` 전후로 앱 커밋 성공 시각을 재는 별도 하네스가 필요하다.
6. **fsync 가정** — `fsync=on`이지만 스토리지 캐시 손실(전원 장애)은 모델링하지 않는다.
7. **표본 5회(일부 3회)** — p50과 min–max만 신뢰하고, 소수점 비교는 하지 않는다. promote가 두 갈래로 갈린 원인과 5초 꼬리의 발생 조건은 미확정이다(꼬리는 11회 중 1회).

## 7. 파일 구조

```
ha-failover-lab/
├── docker-compose.yml              # postgres:16.2 primary + standby(자동 pg_basebackup)
├── requirements.txt                # 호스트 하네스용 psycopg3
├── docs/
│   └── failover-benchmark.svg      # RTO·TPS·유실 커밋 차트(runs.csv에서 생성)
├── scripts/
│   ├── setup_cluster.sh            # 네이티브 2노드 구성(initdb→basebackup→스트리밍 확인)
│   ├── teardown_cluster.sh         # 정지/삭제
│   ├── test_failover.sh            # ★ 1회 실험: 부하→샘플→크래시→promote→RTO 분석
│   ├── run_matrix.sh               # 시나리오 N회 반복(회차마다 새 클러스터)
│   ├── load_client.py              # 커밋 ack 원장을 남기는 부하 생성기
│   ├── wan_relay.py                # 복제 경로 지연 주입(편도 20ms)
│   ├── analyze.py                  # RTO·검지·promote·유실 차집합 계산 → run.json/csv
│   ├── summary.py                  # runs.csv → 요약 표
│   └── plot_benchmark.py           # runs.csv → docs/failover-benchmark.svg (의존성 없음)
├── terraform/rds-aurora-minimal/   # main.tf / variables.tf / outputs.tf (Multi-AZ + replica)
└── results/2026-12-11/             # runs.csv, SUMMARY.md, env.txt, 실행 23개 폴더(원자료)
    └── tail-check/                 # promote 5초 꼬리 원자료 + 같은 조건 재확인 5회
```

원자료 로그에 찍힌 실행 경로는 `$LAB_ROOT`(`scripts`의 `LAB_ROOT` 기본값, 저장소 안 `run/`)로
마스킹했습니다. 측정에 쓴 절대경로를 그대로 공개하지 않기 위한 것이고, 로그의 나머지 값
(시각·PID·LSN·포트)은 손대지 않았습니다.

## 8. 다음에 이 랩에 붙일 것

- `pg_rewind`로 **원래 primary를 replica로 되돌리는** 복구 절차까지 재기(현재는 회차마다 클러스터 재생성).
- Patroni + etcd로 **검지·승격 결정까지 포함한 RTO** 재기.
- RDS에서 같은 하네스로 `failover-db-instance` 시간 측정(Terraform은 이미 준비돼 있다).
- `synchronous_commit=remote_write` / `remote_apply`별 지연·유실 비교(sync의 세 단계).
- `wal_retrieve_retry_interval`을 500ms로 낮춰 promote 5초 꼬리가 사라지는지 확인(§2-2의 관측).

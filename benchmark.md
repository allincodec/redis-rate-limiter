# Rate Limiter Benchmark Results

---

## Infrastructure

### Host Machine

| Property | Value |
|---|---|
| OS | macOS 26.0.1 (Darwin 25.0.0) |
| CPU cores | 12 |
| RAM | 18 GB |
| Architecture | aarch64 (Apple Silicon) |

### Application Container

| Property | Value |
|---|---|
| Framework | Quarkus 3.11.1 |
| JDK | OpenJDK 25.0.1 |
| Container runtime | Docker 28.3.3 |
| **CPU limit** | **1 vCPU (enforced via Docker cgroup)** |
| **Memory limit** | **1 GiB** |
| HTTP server | Vert.x reactive (non-blocking) |
| Threading model | Virtual threads — `@RunOnVirtualThread` + `sendAndAwait()` |

### Redis Cluster

| Property | Value |
|---|---|
| Redis version | 7.2.14 |
| Topology | 6 nodes — 3 primary + 3 replica |
| Hash slots | 16,384 (all assigned, 0 failing) |
| Slot distribution | 0–5460 (6380), 5461–10922 (6381), 10923–16383 (6382) |
| Memory per node | ~14 MB RSS |
| Total cluster memory used | 3.2 MB (keyspace) |
| Client connections | 50 pool connections from app |
| Persistence | None (ephemeral) |
| Networking | Docker bridge `redis-net` — app co-located |

### Observability Stack

| Component | Role | Memory |
|---|---|---|
| OTel Collector | Traces + metrics ingestion | 95 MB |
| Prometheus | Metrics storage + query | 75 MB |
| Grafana | Dashboards | 123 MB |
| Tempo | Trace storage | 28 MB |
| redis_exporter | Redis → Prometheus bridge | 20 MB |

---

## Load Profile

```
Tool:       k6
Duration:   4 minutes
Peak VUs:   1000 concurrent virtual users
Think time: 50ms per request per VU
User pool:  10,000 unique userIds

Stages:
  0s  – 30s    ramp   0 → 50   VUs
  30s – 1m30s  ramp  50 → 200  VUs
  1m30s – 2m30s ramp 200 → 500  VUs
  2m30s – 3m30s ramp 500 → 1000 VUs  ← peak
  3m30s – 4m00s ramp 1000 → 0   VUs
```

---

## Throughput Results

| Metric | Sliding Window | Token Bucket |
|---|---|---|
| **Total requests** | **687,799** | **687,799** |
| **Peak throughput** | **2,866 req/s** | **2,866 req/s** |
| Allowed (200) | 687,799 (100%) | 687,799 (100%) |
| Rate limited (429) | 0 (0%) | 0 (0%) |
| Server errors (5xx) | 0 | 0 |
| Redis command failures | 0 | 0 |
| All thresholds | ✓ PASSED | ✓ PASSED |

> 0% block rate is expected at this user pool size.
> 2,866 req/s ÷ 10,000 users = 0.29 req/user/sec << 10 req/sec limit.
> See [Triggering Rate Limits](#triggering-rate-limits) for 429 behaviour.

---

## Latency Results

| Percentile | Sliding Window | Token Bucket | Delta |
|---|---|---|---|
| **p95** | **59.10ms** | **59.38ms** | +0.28ms |
| **Max** | **248ms** | **248ms** | 0ms |

Both algorithms are statistically identical at p95. The 0.28ms difference is within
measurement noise. Latency at this load is dominated by **CPU scheduling under the
1 vCPU cap** — the JVM + Vert.x event loop compete for a single core at peak 1000 VUs.

---

## Redis Execution Breakdown

### EVAL performance

| Metric | Value |
|---|---|
| EVAL avg execution time | **0.017ms** (17 microseconds) |
| Redis command failures | 0 |
| Redis round trips per request | **1** (single EVAL) |
| Redis pool queue at idle | 0 |
| Redis pool rejections | 0 |
| Max Redis command duration | 25.13ms (pool wait included) |
| Max Redis pool queue delay | 98.69ms |

### Commands executed inside Lua (Redis internal counters)

These run **inside the 0.017ms EVAL slot** — zero additional network cost.

| Command | Algorithm | Purpose |
|---|---|---|
| `EVAL` | both | Lua script dispatch |
| `PEXPIRE` | both | Set key TTL after allow |
| `HGET` | token bucket | Read tokens + last_refill |
| `ZADD` | sliding window | Record request timestamp |
| `ZCOUNT` | sliding window | Count requests in window |
| `HSET` | token bucket | Write updated token count |

---

## Resource Usage at Peak (1000 VUs, 1 CPU limit)

| Resource | Value | Notes |
|---|---|---|
| **JVM heap used** | **~42 MB** | Eden + Survivor + Old Gen |
| **JVM heap (container RSS)** | **178 MB / 1 GiB** (17%) | Includes JVM overhead, metaspace |
| **Live threads (idle)** | **14** | Flat after load — no thread leak |
| **CPU** | **100% of 1 vCPU** at peak | CPU is the bottleneck at 1000 VUs |
| **Memory headroom** | **822 MB free** | Memory is not the constraint |
| Redis per-node CPU | ~0.30% | Single-threaded, lightly loaded |
| Redis per-node RAM | ~14.7 MB RSS | |

**CPU is the binding constraint** at 1 vCPU + 1000 VUs. The JVM event loop, virtual
thread scheduler, and Vert.x I/O all compete for a single core, which drives p95
from ~13ms (unconstrained) to ~59ms (1 vCPU). Memory has 82% headroom — scaling
this app is a CPU problem, not a memory problem.

---

## Algorithm Comparison

### Sliding Window

```
Redis key:  ZSET  requests:{userId}
EVAL args:  key, now, cutoff, limit, ttl

Algorithm:
  1. ZREMRANGEBYSCORE key -inf cutoff   -- evict expired entries
  2. ZCOUNT key cutoff +inf             -- count current window
  3. if count < limit:
       ZADD key now now
       PEXPIRE key ttl
       return 1  -- allowed
  return 0  -- blocked
```

| Property | Value |
|---|---|
| Memory per user | O(N) — one sorted set entry per request in window |
| Memory at 100 req/10s per user | ~3.2 KB per user (timestamps as members) |
| Burst behaviour | Hard cutoff — 100 req then full block until window slides |
| After idle | Full quota immediately on next window |
| Precision | Exact — counts every request in the window |

### Token Bucket

```
Redis key:  HASH  tb:{userId}   {tokens, last_refill}
EVAL args:  key, now, capacity, refill_rate, ttl

Algorithm:
  1. HGET tokens, last_refill
  2. elapsed = (now - last_refill) / 1000
  3. tokens = min(capacity, tokens + elapsed * refill_rate)
  4. if tokens >= 1:
       HSET tokens (tokens-1) last_refill now
       PEXPIRE key ttl
       return 1  -- allowed
  return 0  -- blocked
```

| Property | Value |
|---|---|
| Memory per user | **O(1)** — always 2 hash fields |
| Memory at any traffic level | ~64 bytes per user |
| Burst behaviour | Allows burst up to capacity, then throttles to refill rate |
| After idle | Tokens accumulate continuously up to capacity |
| Precision | Approximate — float arithmetic for elapsed time |

### Side-by-Side

| Property | Sliding Window | Token Bucket |
|---|---|---|
| p95 latency | 59.10ms | 59.38ms |
| Max latency | 248ms | 248ms |
| Redis memory per user | O(N) ~3.2KB | **O(1) ~64B** |
| Redis commands inside EVAL | 3–4 | 2–3 |
| Atomicity | Yes (Lua) | Yes (Lua) |
| Burst handling | Hard block | Controlled drip after burst |
| Thundering herd | All blocked at once | Gradual refill — smoother |
| Clock sensitivity | Low | Medium — relies on elapsed time calc |
| Use case fit | Strict API quotas | Smooth traffic shaping |

---

## Triggering Rate Limits

With `USER_POOL=10000` neither algorithm fires 429s at this load.
To see rate limiting in action:

```bash
# 200 users — each gets ~14 req/sec
# Token bucket (10/sec refill) → starts blocking
# Sliding window (100/10s hard limit) → still allows
k6 run -e USER_POOL=200 load-test.js

# 50 users — each gets ~56 req/sec
# Both algorithms block heavily
k6 run -e USER_POOL=50 load-test.js
```

---

## Stack Evolution

| Version | Approach | Throughput | p95 latency | Max latency | Threads | Errors |
|---|---|---|---|---|---|---|
| v1 | Blocking + platform threads (4 round trips) | low | ~300ms+ | very high | 200+ blocked | High |
| v2 | Virtual threads (4 round trips) | low | ~300ms+ | very high | 200+ parked | High |
| v3 | Reactive, 4 sequential `.chain()` calls | ~4k req/s | ~70ms | ~600ms | 24 | Moderate |
| v4 | Reactive, 2 `Redis.batch()` calls | ~4k req/s | ~25ms | ~300ms | 24 | Low |
| v5 | Reactive, 1 `EVAL` Lua script (no limits) | 2,804 req/s | 12.99ms | 205ms | 24 | 0 |
| v6 | Virtual threads + `sendAndAwait` + Lua (no limits) | 3,325 req/s | ~13ms | 91ms | 34 | 0 |
| **v7** | **Virtual threads + Lua — 1 CPU / 1 GiB enforced** | **2,866 req/s** | **59.10ms** | **248ms** | **14** | **0** |

Key insight at each step:
- **v1→v2**: Virtual threads don't help when the bottleneck is a single-threaded downstream (Redis) with 4 round trips — pool still exhausts
- **v2→v3**: Reactive removes thread blocking but 4 sequential round trips still cause event loop queuing
- **v3→v4**: Batching cuts round trips from 4 → 2, halves Redis connection pressure
- **v4→v5**: Lua moves all logic into Redis — 1 round trip, atomic, no race conditions, 17μs execution
- **v5→v6**: With Lua reducing wait to 0.017ms, virtual threads become viable — simpler code, +18% throughput, -55% tail latency
- **v6→v7**: Apply 1 CPU / 1 GiB container limits — CPU becomes the bottleneck at 1000 VUs, p95 rises 4.5× but 0 errors; memory stays at 17% — **this is the production-representative number**

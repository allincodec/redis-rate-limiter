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
| CPU limit | None (shared host) |
| Memory limit | None (used 325 MB peak) |
| HTTP server | Vert.x reactive (non-blocking) |
| Threading model | Reactive event loop — **24 threads at peak 1000 VUs** |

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
| OTel Collector | Traces + metrics ingestion | 77 MB |
| Prometheus | Metrics storage + query | 78 MB |
| Grafana | Dashboards | 120 MB |
| Tempo | Trace storage | 25 MB |
| redis_exporter | Redis → Prometheus bridge | 18 MB |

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
| **Total requests** | **830,424** | **830,424** |
| **Peak throughput** | **2,804 req/s** | **2,804 req/s** |
| Allowed (200) | 830,424 (100%) | 830,424 (100%) |
| Rate limited (429) | 0 (0%) | 0 (0%) |
| Server errors (5xx) | 0 | 0 |
| All thresholds | ✓ PASSED | ✓ PASSED |

> 0% block rate is expected at this user pool size.
> 2,804 req/s ÷ 10,000 users = 0.28 req/user/sec << 10 req/sec limit.
> See [Triggering Rate Limits](#triggering-rate-limits) for 429 behaviour.

---

## Latency Results

| Percentile | Sliding Window | Token Bucket | Delta |
|---|---|---|---|
| **Avg** | **2.19ms** | **2.21ms** | +0.02ms |
| **p95** | **12.99ms** | **13.04ms** | +0.05ms |
| Max | 205ms | 205ms | 0ms |

Both algorithms are statistically identical. The sub-0.1ms difference is within
measurement noise. At this load, **response time is dominated by network + Vert.x
overhead**, not Redis execution time.

---

## Redis Execution Breakdown

### EVAL performance

| Metric | Value |
|---|---|
| EVAL avg execution time | **0.017ms** (17 microseconds) |
| Total EVAL calls | 550,763 |
| Redis round trips per request | **1** (single EVAL, down from 4) |
| Redis avg overall command latency | 0.099ms |

### Commands executed inside Lua (Redis internal counters)

These run **inside the 0.017ms EVAL slot** — zero additional network cost.

| Command | Total calls | Algorithm | Purpose |
|---|---|---|---|
| `EVAL` | 550,763 | both | Lua script dispatch |
| `PEXPIRE` | 550,763 | both | Set key TTL after allow |
| `HGET` | 549,675 | token bucket | Read tokens + last_refill |
| `ZADD` | 275,925 | sliding window | Record request timestamp |
| `ZCOUNT` | 275,925 | sliding window | Count requests in window |
| `HSET` | 274,838 | token bucket | Write updated token count |

> `HGET` calls ≈ `EVAL` calls because token bucket does HGET on every request.
> `ZADD` + `ZCOUNT` ≈ half of EVAL because sliding window only writes on allowed requests.

---

## Resource Usage at Peak (1000 VUs)

| Resource | Value | Notes |
|---|---|---|
| **JVM heap** | **102 MB** | Eden + Survivor + Old Gen |
| **Live threads** | **24** | Flat — does not grow with VUs |
| **Process CPU** | **~0.1%** | I/O-bound, not CPU-bound |
| App container RAM | 325 MB | Includes JVM overhead |
| Redis per-node CPU | ~0.25% | Single-threaded, lightly loaded |
| Redis per-node RAM | 14 MB RSS | |

**24 threads handling 1000 concurrent VUs** is the reactive model's key advantage.
A blocking approach (Jedis + platform threads) would show 500–1000 threads here,
with corresponding GC pressure and context-switch overhead.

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
| Avg latency | 2.19ms | 2.21ms |
| p95 latency | 12.99ms | 13.04ms |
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

| Version | Approach | p95 latency | Threads at 1000 VUs | Error rate |
|---|---|---|---|---|
| v1 | Blocking + platform threads (4 round trips) | ~300ms+ | 200+ blocked | High (pool exhaustion) |
| v2 | Virtual threads (4 round trips) | ~300ms+ | 200+ parked | High (same Redis ceiling) |
| v3 | Reactive, 4 sequential `.chain()` calls | ~70ms | 24 | Moderate (queue buildup) |
| v4 | Reactive, 2 `Redis.batch()` calls | ~25ms | 24 | Low |
| **v5** | **Reactive, 1 `EVAL` Lua script** | **12.99ms** | **24** | **0** |

Key insight at each step:
- **v1→v2**: Virtual threads don't help when bottleneck is a single-threaded downstream (Redis)
- **v2→v3**: Reactive removes thread blocking but 4 sequential round trips still cause queuing
- **v3→v4**: Batching cuts round trips from 4 → 2, halves Redis connection pressure
- **v4→v5**: Lua moves all logic into Redis — 1 round trip, atomic, no race conditions, 17μs execution

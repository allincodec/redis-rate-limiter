# Redis Rate Limiter

A high-performance, reactive rate limiter built on **Quarkus** + **Redis Cluster** with full observability. Implements two algorithms — **Sliding Window** and **Token Bucket** — both backed by atomic Lua scripts executing in a single Redis round trip.

---

## Features

- **Two rate limiting algorithms** — Sliding Window and Token Bucket, running side by side for comparison
- **Atomic Lua scripts** — all Redis logic in one `EVAL` call, no race conditions, 0.017ms execution time
- **Reactive stack** — Vert.x event loop, `Uni<Response>` all the way, 24 threads at 1000 concurrent users
- **Redis Cluster** — 6-node cluster (3 primary + 3 replica), automatic slot routing via `CRC16 % 16384`
- **Full observability** — OpenTelemetry traces, Prometheus metrics, Grafana dashboards, Tempo trace storage
- **Load tested** — k6 ramp to 1000 VUs, 2,804 req/s peak, p95 < 13ms, zero errors

---

## Architecture

```
  k6 / curl
      │ HTTP
      ▼
┌─────────────────────────────────────────────────────┐
│                   redis-net (Docker bridge)          │
│                                                      │
│  ┌──────────────────────┐   ┌────────────────────┐  │
│  │   Quarkus :8080       │   │   Redis Cluster    │  │
│  │                       │   │                    │  │
│  │  /rate-limit          │   │  6380 primary      │  │
│  │  SlidingWindow        ├──►│  6381 primary      │  │
│  │                       │   │  6382 primary      │  │
│  │  /token-bucket        │   │  6383-85 replicas  │  │
│  │  TokenBucket          │   │                    │  │
│  │                       │   │  EVAL Lua script   │  │
│  │  Vert.x event loop    │   │  1 round trip      │  │
│  └──────────┬────────────┘   └────────────────────┘  │
│             │ OTLP gRPC                               │
│  ┌──────────▼────────────┐                           │
│  │   OTel Collector      │                           │
│  └──────────┬────────────┘                           │
└─────────────┼───────────────────────────────────────┘
              │
   ┌──────────┴──────────┐
   ▼                     ▼
Tempo (traces)    Prometheus (metrics)
                         │
                  Grafana :3000
```

---

## Algorithms

### Sliding Window (`/rate-limit`)

Counts requests in a rolling time window using a Redis sorted set. Hard cutoff — once the limit is reached, all requests block until the window slides.

```lua
ZREMRANGEBYSCORE key -inf cutoff   -- evict expired entries
count = ZCOUNT key cutoff +inf     -- count current window
if count < limit then
    ZADD key now now
    PEXPIRE key ttl
    return 1  -- allowed
end
return 0  -- blocked
```

- **Key**: `ZSET requests:{userId}`
- **Memory**: O(N) — one entry per request in window (~3.2KB at 100 req/10s)
- **Behaviour**: 100 requests allowed → hard block → unblocks as window slides

### Token Bucket (`/token-bucket`)

Tokens refill at a fixed rate. Allows bursts up to capacity, then throttles to the refill rate.

```lua
tokens, last_refill = HGET key tokens/last_refill
elapsed = (now - last_refill) / 1000
tokens = min(capacity, tokens + elapsed * refill_rate)
if tokens >= 1 then
    HSET key tokens (tokens-1) last_refill now
    PEXPIRE key ttl
    return 1  -- allowed
end
return 0  -- blocked
```

- **Key**: `HASH tb:{userId}` with fields `tokens`, `last_refill`
- **Memory**: O(1) — always 2 fields (~64 bytes per user)
- **Behaviour**: burst up to 100 → 10 req/sec trickle as tokens refill

---

## Sharding

Redis Cluster shards data across 3 primary nodes using **hash slots**.

```
16,384 slots total, divided evenly:

  redis-6380 (primary)  →  slots   0 – 5460
  redis-6381 (primary)  →  slots 5461 – 10922
  redis-6382 (primary)  →  slots 10923 – 16383

  redis-6383  →  replica of 6382
  redis-6384  →  replica of 6380
  redis-6385  →  replica of 6381
```

**How a key is routed:**

```
key = "requests:user123"
slot = CRC16("requests:user123") % 16384  →  e.g. slot 8142
slot 8142 is owned by redis-6381
→ EVAL sent directly to redis-6381
```

This is handled automatically by the Vert.x Redis cluster client via `FindKeysKeynum` — it reads `numkeys=1` from the EVAL arguments, extracts `KEYS[1]`, computes the slot, and routes to the correct node. No MOVED redirects under normal operation.

**Why this matters for rate limiting:**

Each user's key always lands on the same node — `requests:user123` always goes to the same primary. This means:
- All 4 Redis commands for a single user (`ZREMRANGEBYSCORE`, `ZCOUNT`, `ZADD`, `PEXPIRE`) execute on **one node**
- The Lua script is valid because all `KEYS[]` are on the same slot
- Load is distributed — 10,000 users spread ~3,333 users per primary

**What happens on node failure:**

```
redis-6381 goes down
  → replica redis-6385 is promoted to primary automatically (cluster gossip)
  → slots 5461–10922 now served by redis-6385
  → ~5s failover window, requests to those slots fail temporarily
```

**MOVED redirect (when it occurs):**

After a failover or resharding, a node may redirect the client to the new owner:
```
Client → redis-6381: EVAL ...
Redis  → MOVED 8142 172.19.0.5:6385
Client → redis-6385: EVAL ...  (retry on correct node)
```

The app must be on the same Docker network (`redis-net`) as Redis so these internal IPs are reachable. This mirrors AWS: app and ElastiCache in the same VPC, MOVED redirects resolve via Route53 private DNS.

---

## Quick Start

### Prerequisites

- Docker + Docker Compose
- Java 21+, Maven 3.9+
- k6 (for load testing)

### Run everything

```bash
# Full stack from scratch (Redis cluster + app + observability)
./start.sh

# After code changes — rebuild app image only
./start.sh rebuild

# Restart app container only (no rebuild)
./start.sh restart
```

### Endpoints

```bash
# Sliding window
curl "http://localhost:8080/rate-limit?userId=user123"

# Token bucket
curl "http://localhost:8080/token-bucket?userId=user123"

# Metrics (Prometheus format)
curl "http://localhost:8080/q/metrics"
```

### Responses

```json
// Allowed
{"allowed": true}

// Rate limited
{"allowed": false, "message": "Rate limit exceeded"}
```

---

## Configuration

```properties
# application.properties

# Sliding window
rate-limiter.window-ms=10000        # 10 second window
rate-limiter.max-requests=100       # 100 requests per window

# Token bucket
rate-limiter.token-bucket.capacity=100      # bucket size
rate-limiter.token-bucket.refill-rate=10    # tokens per second

# Redis cluster
quarkus.redis.hosts=redis://127.0.0.1:6380,...
quarkus.redis.client-type=cluster
quarkus.redis.max-pool-size=50
```

Override Redis hosts for Docker:
```yaml
# redis-docker-compose.yml
environment:
  QUARKUS_REDIS_HOSTS: redis://redis-6380:6380,...
```

---

## Load Testing

```bash
# Default — 10k user pool, ramp to 1000 VUs
k6 run load-test.js

# Trigger 429s — small pool so users hit the limit
k6 run -e USER_POOL=200 load-test.js   # token bucket blocks at >10 req/s
k6 run -e USER_POOL=50  load-test.js   # both algorithms block heavily

# Target different host
k6 run -e BASE_URL=http://your-host:8080 load-test.js
```

### Test scenarios

```bash
# Functional tests — 6 scenarios (missing userId, rate limit, window reset, burst)
./test-rate-limiter.sh
```

---

## Observability

| URL | What |
|---|---|
| http://localhost:3000 | Grafana dashboards (admin/admin) |
| http://localhost:9090 | Prometheus |
| http://localhost:8080/q/metrics | App metrics (Prometheus format) |

### Grafana dashboard panels

- Requests/sec by endpoint (allowed / 429 / 5xx)
- Avg + max latency by endpoint
- p95 / p99 latency by endpoint
- HTTP error rate %
- Redis avg command latency (EVAL, ZADD, HGET, ...)
- Redis ops/sec, memory, connected clients, keyspace hits/misses
- JVM heap, GC pause, GC allocation rate, CPU
- JVM thread states + live/peak thread count

---

## Benchmark Summary

| Metric | Sliding Window | Token Bucket |
|---|---|---|
| Throughput | 2,804 req/s | 2,804 req/s |
| Avg latency | 2.19ms | 2.21ms |
| p95 latency | 12.99ms | 13.04ms |
| Redis EVAL time | 0.017ms | 0.017ms |
| Memory per user | O(N) ~3.2KB | O(1) ~64B |
| JVM threads at 1000 VUs | 24 | 24 |

See [benchmark.md](benchmark.md) for full results including infra details, Redis command breakdown, and stack evolution.

---

## Stack Evolution

| Version | Approach | p95 | Threads at 1000 VUs |
|---|---|---|---|
| v1 | Blocking + platform threads | ~300ms+ | 200+ blocked |
| v2 | Virtual threads | ~300ms+ | 200+ parked |
| v3 | Reactive, 4 sequential round trips | ~70ms | 24 |
| v4 | Reactive, 2 batched round trips | ~25ms | 24 |
| **v5** | **Reactive + Lua (1 round trip)** | **12.99ms** | **24** |

---

## Project Structure

```
├── src/main/java/io/allincode/
│   ├── RateLimiter.java              # interface — Uni<Boolean> allowRequest()
│   ├── SlidingWindow.java            # sliding window via EVAL
│   ├── RateLimiterResource.java      # GET /rate-limit
│   ├── TokenBucket.java              # token bucket via EVAL
│   └── TokenBucketResource.java      # GET /token-bucket
├── src/main/resources/
│   ├── application.properties
│   ├── sliding_window.lua            # atomic Lua script
│   └── token_bucket.lua              # atomic Lua script
├── observability/
│   ├── otel-collector.yml
│   ├── prometheus.yml
│   ├── tempo.yml
│   └── grafana/provisioning/
├── redis-docker-compose.yml          # Redis cluster + app
├── observability-docker-compose.yml  # OTel + Prometheus + Grafana + Tempo
├── start.sh                          # full/rebuild/restart modes
├── load-test.js                      # k6 comparison load test
├── test-rate-limiter.sh              # functional test scenarios
├── arch.md                           # architecture deep-dive
└── benchmark.md                      # load test results
```

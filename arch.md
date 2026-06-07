# Architecture — Redis Rate Limiter

## Overview

A Redis Cluster-backed sliding window rate limiter built on Quarkus with a fully
reactive stack. Requests hit the Quarkus REST endpoint, which pipelines Redis
commands asynchronously via the Vert.x event loop — no blocking threads, no
connection pool exhaustion.

```
                        ┌──────────────────────────────────────────────────────────────┐
                        │                     redis-net (Docker bridge)                 │
                        │                                                               │
  ┌─────────────┐       │  ┌─────────────────────┐   ┌───────────────────────────┐    │
  │  k6 /       │       │  │   Quarkus App        │   │     Redis Cluster         │    │
  │  curl       ├───────┼─►│   :8080              │   │                           │    │
  └─────────────┘  HTTP │  │                      │   │  ┌────────┐ ┌────────┐   │    │
                        │  │  RateLimiterResource  │   │  │  6380  │ │  6381  │   │    │
                        │  │  (Uni<Response>)      │   │  │PRIMARY │ │PRIMARY │   │    │
                        │  │         │             │   │  └───┬────┘ └───┬────┘   │    │
                        │  │         ▼             │   │      │replica   │replica  │    │
                        │  │  SlidingWindow        │   │  ┌───▼────┐ ┌───▼────┐  │    │
                        │  │  (ReactiveRedisDS)    ├───┼─►│  6384  │ │  6385  │  │    │
                        │  │         │             │   │  └────────┘ └────────┘  │    │
                        │  │  Vert.x event loop    │   │                           │    │
                        │  │  (no blocking threads)│   │  ┌────────┐              │    │
                        │  └─────────────────────┘    │  │  6382  │              │    │
                        │                              │  │PRIMARY │              │    │
                        │  ┌─────────────────────┐    │  └───┬────┘              │    │
                        │  │  OTel Collector      │    │      │replica             │    │
                        │  │  :4317               │    │  ┌───▼────┐              │    │
                        │  └──────────┬──────────┘    │  │  6383  │              │    │
                        │             │                │  └────────┘              │    │
                        └─────────────┼────────────────┴──────────────────────────┘    │
                                      │                                                  │
                        ┌─────────────▼──────────────────────────────────┐              │
                        │  observability stack                            │              │
                        │  Tempo (traces) → Grafana                      │              │
                        │  Prometheus (metrics) → Grafana                │              │
                        └────────────────────────────────────────────────┘
```

---

## Components

### Quarkus App — Reactive Stack

| Class | Role |
|---|---|
| `RateLimiterResource` | JAX-RS endpoint returning `Uni<Response>` — non-blocking all the way |
| `RateLimiter` | Interface returning `Uni<Boolean>` |
| `SlidingWindow` | Implements sliding window using `ReactiveRedisDataSource` |

**Why reactive instead of virtual threads:**

```
Virtual threads + blocking Redis:
  1000 virtual threads → all block on pool → Redis single-threaded anyway
  → pool exhaustion → ConnectionPoolTooBusyException

Reactive (Vert.x event loop):
  few event loop threads → pipeline Redis commands async
  → no blocking, no pool exhaustion, Redis fully utilised
```

Redis is single-threaded — more connections never increase its throughput.
Reactive pipelines commands efficiently on the connections available.

### Sliding Window Algorithm

```
Incoming request for userId
          │
          ▼
ZREMRANGEBYSCORE key -inf (now - window)   ← remove expired entries
          │
          ▼
ZCOUNT key (now - window) +inf             ← count requests in window
          │
       count < limit?
          │
    ┌─────┴──────┐
   YES            NO
    │              │
    ▼              ▼
ZADD key now    return false → 429
PEXPIRE key ttl
return true → 200
```

Each userId maps to a sorted set where:
- **Key**: `requests:{userId}`
- **Member**: timestamp in ms
- **Score**: same timestamp (enables range queries)

### Redis Cluster (6 nodes)

| Node | Role | Hash slots | Data port | Bus port |
|---|---|---|---|---|
| redis-6380 | Primary | 0 – 5460 | 6380 | 16380 |
| redis-6381 | Primary | 5461 – 10922 | 6381 | 16381 |
| redis-6382 | Primary | 10923 – 16383 | 6382 | 16382 |
| redis-6384 | Replica of 6380 | — | 6384 | 16384 |
| redis-6385 | Replica of 6381 | — | 6385 | 16385 |
| redis-6383 | Replica of 6382 | — | 6383 | 16383 |

**Key routing:** `CRC16("requests:user123") % 16384` → slot → node.
MOVED redirects point to internal Docker IPs — reachable because the app
runs on the same `redis-net` network.

**Why app must be on the same Docker network:**
```
App on Mac host:
  connects to 127.0.0.1:6380 ✅
  MOVED → 172.19.0.x (Docker internal) ❌ unreachable from Mac

App inside Docker (redis-net):
  connects to redis-6380:6380 ✅
  MOVED → 172.19.0.x ✅ reachable — same network
```
This mirrors AWS exactly: app and ElastiCache are in the same VPC,
MOVED redirects resolve via Route53 private DNS.

### Gossip Bus
Each node opens a second port (data port + 10000) for node-to-node communication:
- **PING/PONG** — heartbeats to detect dead nodes
- **MEET** — introduces new nodes into the cluster
- **FAIL** — broadcasts when a node is unreachable
- **UPDATE** — propagates slot changes after failover

### Observability Stack

```
Quarkus ──OTLP gRPC──► OTel Collector ──► Tempo (trace storage)
                                    │
                                    └──► Prometheus (metrics)
                                               │
Redis ──► redis_exporter ──► Prometheus        │
                                               ▼
                                           Grafana :3000
```

| Component | Purpose | Port |
|---|---|---|
| OTel Collector | Receives traces/metrics from app, routes to backends | 4317 |
| Tempo | Stores distributed traces | 3200 |
| Prometheus | Scrapes Quarkus `/q/metrics` + redis_exporter | 9090 |
| Grafana | Dashboards for metrics + traces | 3000 |
| redis_exporter | Converts Redis INFO stats to Prometheus format | 9121 |

**Grafana dashboard panels:**
- Requests/sec (allowed vs rate-limited)
- HTTP avg/max latency
- JVM heap by generation (Eden, Survivor, Old Gen)
- JVM GC pause rate + allocation rate
- CPU usage (process vs system)
- JVM thread states (runnable / waiting / timed-waiting / blocked)
- Redis ops/sec per node
- Redis memory per node
- Redis connected clients
- Redis keyspace hits vs misses

---

## Threading Model

| Approach | Threads | Pool | Throughput |
|---|---|---|---|
| Platform threads (original) | 200 blocked | exhausted | limited |
| Virtual threads | 200 parked (cheaper) | still exhausted | same Redis ceiling |
| **Reactive (current)** | **~few event loop** | **not exhausted** | **Redis ceiling fully used** |

Virtual threads help with blocking I/O (JDBC, file). They don't help when
the bottleneck is a single-threaded downstream (Redis). Reactive is the
correct model here.

---

## Local Dev vs AWS

| Concern | Local (Docker Compose) | AWS |
|---|---|---|
| Cluster management | Manual via `cluster-init` container | Managed by ElastiCache |
| Node discovery | Docker DNS (`redis-638x`) on `redis-net` | Route53 private hosted zone |
| MOVED redirect IPs | Docker internal `172.19.0.x` | VPC private IPs `10.0.x.x` |
| Networking | `redis-net` bridge network | VPC + private subnets + security groups |
| Auth | None | AUTH token + TLS (`rediss://`) |
| Config | `redis.conf` file | ElastiCache Parameter Group |
| Persistence | None (ephemeral) | Optional RDB/AOF via parameter group |
| Failover | Automatic (cluster gossip) | Automatic (multi-AZ) |
| DNS resolution | Docker embedded DNS | Route53 |

---

## Running Locally

```bash
./start.sh           # full stack from scratch
./start.sh rebuild   # rebuild app image + restart (after code changes)
./start.sh restart   # restart app container only

k6 run load-test.js  # load test — ramps to 1000 concurrent users
```

#!/bin/bash
set -e

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

info()    { echo -e "${BLUE}[INFO]${NC}  $1"; }
success() { echo -e "${GREEN}[OK]${NC}    $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $1"; }
error()   { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# ── Usage ────────────────────────────────────────────
# ./start.sh           → full stack (first time)
# ./start.sh rebuild   → rebuild app image only, restart app
# ./start.sh restart   → restart app container only (no rebuild)

MODE=${1:-full}

rebuild_app() {
  info "Building Quarkus app image (no cache)..."
  docker-compose -f redis-docker-compose.yml build --no-cache rate-limiter
  success "Image built"

  info "Restarting rate-limiter container..."
  docker-compose -f redis-docker-compose.yml stop rate-limiter
  docker-compose -f redis-docker-compose.yml rm -f rate-limiter
  docker-compose -f redis-docker-compose.yml up -d rate-limiter

  wait_for_app
}

wait_for_app() {
  info "Waiting for app to be ready..."
  for i in {1..40}; do
    status=$(curl -s -o /dev/null -w "%{http_code}" "http://localhost:8080/q/health/ready" 2>/dev/null)
    if [ "$status" = "200" ]; then
      success "App is ready"
      return
    fi
    if [ "$i" = "40" ]; then
      warn "App health check timed out — check: docker logs redis-rate-limiter-rate-limiter-1"
      return
    fi
    echo -n "."
    sleep 3
  done
}

smoke_test() {
  echo ""
  info "Running quick smoke test..."
  response=$(curl -s -w "\n%{http_code}" "http://localhost:8080/rate-limit?userId=smoke-test")
  body=$(echo "$response" | head -1)
  status=$(echo "$response" | tail -1)
  if [ "$status" = "200" ] || [ "$status" = "429" ]; then
    success "Smoke test passed — status: $status | $body"
  else
    warn "Smoke test unexpected status: $status | $body"
  fi
}

print_summary() {
  echo ""
  echo "================================================"
  echo "              Stack is ready!                   "
  echo "================================================"
  echo ""
  echo -e "  ${GREEN}Rate Limiter API${NC}   →  http://localhost:8080/rate-limit?userId=test"
  echo -e "  ${GREEN}App Logs${NC}           →  docker logs -f redis-rate-limiter-rate-limiter-1"
  echo -e "  ${GREEN}Grafana${NC}            →  http://localhost:3000  (admin / admin)"
  echo -e "  ${GREEN}Prometheus${NC}         →  http://localhost:9090"
  echo -e "  ${GREEN}OTel Collector${NC}     →  localhost:4317 (gRPC)"
  echo ""
  echo -e "  Run load test:  ${YELLOW}k6 run load-test.js${NC}"
  echo ""
}

# ── rebuild mode: rebuild image + restart app only ───
if [ "$MODE" = "rebuild" ]; then
  echo ""
  echo "================================================"
  echo "         Rebuilding App Image                   "
  echo "================================================"
  echo ""
  rebuild_app
  smoke_test
  print_summary
  exit 0
fi

# ── restart mode: restart app container only ─────────
if [ "$MODE" = "restart" ]; then
  echo ""
  echo "================================================"
  echo "         Restarting App Container               "
  echo "================================================"
  echo ""
  info "Restarting rate-limiter container..."
  docker-compose -f redis-docker-compose.yml restart rate-limiter
  wait_for_app
  smoke_test
  print_summary
  exit 0
fi

# ── full mode ────────────────────────────────────────
echo ""
echo "================================================"
echo "       Redis Rate Limiter - Full Stack          "
echo "================================================"
echo ""

# ── Teardown ────────────────────────────────────────
info "Tearing down any existing containers..."
docker-compose -f redis-docker-compose.yml down -v --remove-orphans 2>/dev/null || true
docker-compose -f observability-docker-compose.yml down -v --remove-orphans 2>/dev/null || true
success "Cleaned up"

# ── Redis Cluster ────────────────────────────────────
info "Starting Redis cluster..."
docker-compose -f redis-docker-compose.yml up -d redis-6380 redis-6381 redis-6382 redis-6383 redis-6384 redis-6385

info "Waiting for Redis nodes to be ready..."
for port in 6380 6381 6382 6383 6384 6385; do
  until redis-cli -p $port ping 2>/dev/null | grep -q PONG; do
    echo -n "."
    sleep 1
  done
  success "redis-$port ready"
done

info "Forming cluster..."
docker-compose -f redis-docker-compose.yml up -d cluster-init

info "Waiting for cluster to form..."
for i in {1..30}; do
  state=$(redis-cli -p 6380 CLUSTER INFO 2>/dev/null | grep cluster_state | cut -d: -f2 | tr -d '[:space:]')
  nodes=$(redis-cli -p 6380 CLUSTER INFO 2>/dev/null | grep cluster_known_nodes | cut -d: -f2 | tr -d '[:space:]')
  if [ "$state" = "ok" ] && [ "$nodes" = "6" ]; then
    success "Cluster formed — state: $state, nodes: $nodes"
    break
  fi
  if [ "$i" = "30" ]; then
    error "Cluster failed to form in time. Check: docker logs redis-rate-limiter-cluster-init-1"
  fi
  echo -n "."
  sleep 2
done

# ── Observability Stack ──────────────────────────────
info "Starting observability stack (OTel, Prometheus, Tempo, Grafana)..."
docker-compose -f observability-docker-compose.yml up -d
success "Observability stack started"

# ── Build & Start App ────────────────────────────────
rebuild_app
smoke_test
print_summary

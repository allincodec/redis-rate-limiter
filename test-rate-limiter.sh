#!/bin/bash

BASE_URL="http://localhost:8080/rate-limit"
USER1="user123"
USER2="user456"

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

pass() { echo -e "${GREEN}[PASS]${NC} $1"; }
fail() { echo -e "${RED}[FAIL]${NC} $1"; }
info() { echo -e "${YELLOW}[INFO]${NC} $1"; }

echo "================================================"
echo "        Redis Rate Limiter - API Tests          "
echo "================================================"

# ── Scenario 1: Missing userId ──────────────────────
echo ""
info "Scenario 1: Missing userId → expect 400"
status=$(curl -s -o /dev/null -w "%{http_code}" "$BASE_URL")
if [ "$status" == "400" ]; then
  pass "Got 400 Bad Request"
else
  fail "Expected 400, got $status"
fi

# ── Scenario 2: First 100 requests allowed ──────────
echo ""
info "Scenario 2: First 100 requests for $USER1 → expect all allowed (200)"
all_passed=true
for i in {1..100}; do
  response=$(curl -s -w "\n%{http_code}" "$BASE_URL?userId=$USER1")
  status=$(echo "$response" | tail -1)
  if [ "$status" != "200" ]; then
    fail "Request $i: expected 200, got $status"
    all_passed=false
  fi
done
$all_passed && pass "All 100 requests allowed"

# ── Scenario 3: 101st request rate limited ──────────
echo ""
info "Scenario 3: 101st request for $USER1 → expect rate limited (429)"
response=$(curl -s -w "\n%{http_code}" "$BASE_URL?userId=$USER1")
body=$(echo "$response" | head -1)
status=$(echo "$response" | tail -1)
if [ "$status" == "429" ]; then
  pass "Request 101: rate limited | $body"
else
  fail "Expected 429, got $status | $body"
fi

# ── Scenario 4: Different user is not affected ──────
echo ""
info "Scenario 4: Different user ($USER2) → expect allowed (200)"
response=$(curl -s -w "\n%{http_code}" "$BASE_URL?userId=$USER2")
body=$(echo "$response" | head -1)
status=$(echo "$response" | tail -1)
if [ "$status" == "200" ]; then
  pass "$USER2 not affected by $USER1's limit | $body"
else
  fail "Expected 200 for $USER2, got $status | $body"
fi

# ── Scenario 5: Window reset after expiry ───────────
echo ""
info "Scenario 5: Wait for window to reset (11s) → expect $USER1 allowed again"
info "Waiting 11 seconds..."
sleep 11
response=$(curl -s -w "\n%{http_code}" "$BASE_URL?userId=$USER1")
body=$(echo "$response" | head -1)
status=$(echo "$response" | tail -1)
if [ "$status" == "200" ]; then
  pass "Window reset, request allowed again | $body"
else
  fail "Expected 200 after window reset, got $status | $body"
fi

# ── Scenario 6: Burst 100 requests rapidly ──────────
echo ""
info "Scenario 6: Rapid burst — 100 allowed then blocked"
all_passed=true
for i in {1..100}; do
  response=$(curl -s -w "\n%{http_code}" "$BASE_URL?userId=burst-user")
  status=$(echo "$response" | tail -1)
  if [ "$status" != "200" ]; then
    fail "Burst $i: unexpected status $status"
    all_passed=false
  fi
done
$all_passed && pass "All 100 burst requests allowed"

response=$(curl -s -w "\n%{http_code}" "$BASE_URL?userId=burst-user")
status=$(echo "$response" | tail -1)
body=$(echo "$response" | head -1)
if [ "$status" == "429" ]; then
  pass "Burst 101: correctly rate limited | $body"
else
  fail "Burst 101: expected 429, got $status | $body"
fi

echo ""
echo "================================================"
echo "                 Tests Complete                 "
echo "================================================"

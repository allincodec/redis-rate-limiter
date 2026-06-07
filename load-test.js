import http from 'k6/http';
import { check, sleep } from 'k6';
import { Counter, Rate, Trend } from 'k6/metrics';

// Sliding window metrics
const swAllowed  = new Counter('sw_allowed');
const swBlocked  = new Counter('sw_blocked');
const swErrors   = new Rate('sw_error_rate');
const swLatency  = new Trend('sw_latency_ms', true);

// Token bucket metrics
const tbAllowed  = new Counter('tb_allowed');
const tbBlocked  = new Counter('tb_blocked');
const tbErrors   = new Rate('tb_error_rate');
const tbLatency  = new Trend('tb_latency_ms', true);

export const options = {
  stages: [
    { duration: '30s', target: 50   },
    { duration: '1m',  target: 200  },
    { duration: '1m',  target: 500  },
    { duration: '1m',  target: 1000 },
    { duration: '30s', target: 0    },
  ],
  thresholds: {
    http_req_duration: ['p(95)<200'],
    http_req_failed:   ['rate<0.01'],
    sw_error_rate:     ['rate<0.01'],
    tb_error_rate:     ['rate<0.01'],
  },
};

const BASE_URL  = __ENV.BASE_URL  || 'http://localhost:8080';
const USER_POOL = parseInt(__ENV.USER_POOL || '10000');

export default function () {
  const userId = `user-${Math.floor(Math.random() * USER_POOL)}`;

  // ── Sliding window ────────────────────────────────────────
  const sw = http.get(`${BASE_URL}/rate-limit?userId=${userId}`);
  swLatency.add(sw.timings.duration);
  check(sw, { 'sw: no 5xx': (r) => r.status < 500 });
  if (sw.status === 200) swAllowed.add(1);
  if (sw.status === 429) swBlocked.add(1);
  swErrors.add(sw.status >= 500 || sw.status === 0 ? 1 : 0);

  sleep(0.05);

  // ── Token bucket ──────────────────────────────────────────
  const tb = http.get(`${BASE_URL}/token-bucket?userId=${userId}`);
  tbLatency.add(tb.timings.duration);
  check(tb, { 'tb: no 5xx': (r) => r.status < 500 });
  if (tb.status === 200) tbAllowed.add(1);
  if (tb.status === 429) tbBlocked.add(1);
  tbErrors.add(tb.status >= 500 || tb.status === 0 ? 1 : 0);

  sleep(0.01);
}

export function handleSummary(data) {
  const swTotal = (data.metrics.sw_allowed?.values?.count || 0)
                + (data.metrics.sw_blocked?.values?.count || 0);
  const tbTotal = (data.metrics.tb_allowed?.values?.count || 0)
                + (data.metrics.tb_blocked?.values?.count || 0);
  const swBlock = data.metrics.sw_blocked?.values?.count || 0;
  const tbBlock = data.metrics.tb_blocked?.values?.count || 0;

  const fmt = (v) => v != null ? v.toFixed(2) : 'n/a';

  console.log('\n============================================================');
  console.log('              Rate Limiter Comparison                       ');
  console.log('============================================================');
  console.log(`                       Sliding Window      Token Bucket`);
  console.log(`Total requests       : ${String(swTotal).padStart(14)}  ${String(tbTotal).padStart(14)}`);
  console.log(`Allowed (200)        : ${String(data.metrics.sw_allowed?.values?.count || 0).padStart(14)}  ${String(data.metrics.tb_allowed?.values?.count || 0).padStart(14)}`);
  console.log(`Rate Limited (429)   : ${String(swBlock).padStart(14)}  ${String(tbBlock).padStart(14)}`);
  console.log(`Block rate           : ${String(((swBlock/swTotal)*100).toFixed(1)+'%').padStart(14)}  ${String(((tbBlock/tbTotal)*100).toFixed(1)+'%').padStart(14)}`);
  console.log(`p50 latency          : ${String(fmt(data.metrics.sw_latency_ms?.values?.['p(50)'])+'ms').padStart(14)}  ${String(fmt(data.metrics.tb_latency_ms?.values?.['p(50)'])+'ms').padStart(14)}`);
  console.log(`p95 latency          : ${String(fmt(data.metrics.sw_latency_ms?.values?.['p(95)'])+'ms').padStart(14)}  ${String(fmt(data.metrics.tb_latency_ms?.values?.['p(95)'])+'ms').padStart(14)}`);
  console.log(`p99 latency          : ${String(fmt(data.metrics.sw_latency_ms?.values?.['p(99)'])+'ms').padStart(14)}  ${String(fmt(data.metrics.tb_latency_ms?.values?.['p(99)'])+'ms').padStart(14)}`);
  console.log('============================================================\n');
  return {};
}

import http from 'k6/http';
import { check } from 'k6';
import { Counter, Rate } from 'k6/metrics';

const TARGET_URL = __ENV.TARGET_URL || 'http://10.77.0.11';
const RPS = parseInt(__ENV.RPS || '50', 10);
const WARMUP = __ENV.WARMUP || '1m';
const DURATION = __ENV.DURATION || '5m';
const ATTACK_RATE = parseFloat(__ENV.ATTACK_RATE || '0');

const attackTotal = new Counter('attack_requests_total');
const attackBlocked = new Counter('attack_requests_blocked_403');
const benign403 = new Counter('benign_requests_403');
const benignErrorRate = new Rate('benign_error_rate');

// Three real read-only GET endpoints of SOS Animales with fixed weights:
//   50% GET /
//   30% GET /animals/list
//   20% GET /sterilization/campaigns
function pickBenignPath() {
  const r = Math.random();
  if (r < 0.50) return '/';
  if (r < 0.80) return '/animals/list';
  return '/sterilization/campaigns';
}

// Malicious payloads from caddy-waf go-ftw CRS 942 (SQLi) and 941 (XSS) suites
const ATTACK_PATHS = [
  '/?cat=1+UNION+SELECT+1,2,table_name+FROM+information_schema.tables--',
  '/?q=%3Cscript%3Ealert(1)%3C/script%3E',
];

export const options = {
  discardResponseBodies: true,
  scenarios: {
    constant_load: {
      executor: 'constant-arrival-rate',
      rate: RPS,
      timeUnit: '1s',
      duration: DURATION,
      preAllocatedVUs: Math.max(20, Math.ceil(RPS * 0.5)),
      maxVUs: Math.max(100, RPS * 2),
    },
  },
};

export default function () {
  if (ATTACK_RATE > 0 && Math.random() < ATTACK_RATE) {
    const path = ATTACK_PATHS[Math.floor(Math.random() * ATTACK_PATHS.length)];
    const res = http.get(`${TARGET_URL}${path}`, { tags: { traffic: 'attack' } });
    attackTotal.add(1);
    if (res.status === 403) {
      attackBlocked.add(1);
    }
    return;
  }

  const path = pickBenignPath();
  const res = http.get(`${TARGET_URL}${path}`, { tags: { traffic: 'benign' } });
  if (res.status === 403) {
    benign403.add(1);
  }
  const ok = check(res, { 'status is 200': (r) => r.status === 200 });
  benignErrorRate.add(!ok);
}

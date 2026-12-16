// Port of roles/plan/filter_plugins/wpb_plan.py:capacity_plan for the Pages calculator.
// Integer arithmetic only, so results match the Ansible filter exactly.
// tests/capacity/cases.json is checked against both implementations in CI.

export const PLAN_DEFAULTS = Object.freeze({
  reserved_os_pct: 10,
  reserved_os_min_mb: 512,
  mariadb_buffer_pool_pct: 25,
  mariadb_buffer_pool_min_mb: 128,
  mariadb_buffer_pool_max_mb: 16384,
  mariadb_overhead_mb: 256,
  mariadb_connection_headroom: 20,
  redis_maxmemory_pct: 5,
  redis_maxmemory_min_mb: 64,
  redis_maxmemory_max_mb: 1024,
  opcache_mb: 128,
  fpm_master_mb: 32,
});

export class PlanError extends Error {}

const PM_MODES = Object.freeze(['ondemand', 'dynamic', 'static']);

const fdiv = (a, b) => Math.floor(a / b);
const cdiv = (a, b) => -Math.floor(-a / b);
const clamp = (v, lo, hi) => Math.max(lo, Math.min(hi, v));

export function pmSpares(maxChildren) {
  const start = Math.max(1, cdiv(maxChildren, 4));
  const minSpare = Math.max(1, cdiv(maxChildren, 8));
  const maxSpare = Math.min(maxChildren, Math.max(start, cdiv(maxChildren, 2)));
  return { start_servers: start, min_spare_servers: minSpare, max_spare_servers: maxSpare };
}

export function capacityPlan(sites, memoryMb, knobs = {}) {
  if (knobs === undefined || knobs === null) knobs = {};
  if (typeof knobs !== 'object' || Array.isArray(knobs)) {
    throw new PlanError('knobs must be a mapping');
  }
  const k = { ...PLAN_DEFAULTS, ...knobs };
  if (!Array.isArray(sites) || sites.length === 0) {
    throw new PlanError('sites must be a non-empty list');
  }
  for (const key of Object.keys(PLAN_DEFAULTS)) {
    if (key in k && !Number.isInteger(k[key])) {
      throw new PlanError(`knob ${key} must be an integer, got ${JSON.stringify(k[key])}`);
    }
  }
  if (!Number.isInteger(memoryMb) || memoryMb < 512) {
    throw new PlanError(`memory_mb must be an integer >= 512, got ${memoryMb}`);
  }
  for (const s of sites) {
    if (s === null || typeof s !== 'object' || Array.isArray(s)) {
      throw new PlanError('every site must be a mapping');
    }
    for (const key of ['name', 'weight', 'worker_mb', 'pm', 'min_children', 'max_children_cap']) {
      if (!(key in s)) {
        throw new PlanError(`site ${JSON.stringify(s.name)}: missing ${key}`);
      }
    }
    if (typeof s.name !== 'string' || s.name === '') {
      throw new PlanError(`site ${JSON.stringify(s.name)}: name must be a non-empty string`);
    }
    if (!PM_MODES.includes(s.pm)) {
      throw new PlanError(`site ${s.name}: pm must be one of ${PM_MODES.join(', ')}`);
    }
    const checkInt = (key, lo, hi) => {
      const value = s[key];
      if (!Number.isInteger(value) || value < lo || value > hi) {
        throw new PlanError(`site ${s.name}: ${key} must be an integer in [${lo}, ${hi}], got ${JSON.stringify(value)}`);
      }
    };
    checkInt('weight', 1, 100);
    checkInt('worker_mb', 16, 2048);
    checkInt('min_children', 1, 64);
    checkInt('max_children_cap', s.min_children, 1024);
  }
  const m = memoryMb;
  const reserved = Math.max(k.reserved_os_min_mb, fdiv(m * k.reserved_os_pct, 100));
  let pool = clamp(fdiv(m * k.mariadb_buffer_pool_pct, 100), k.mariadb_buffer_pool_min_mb, k.mariadb_buffer_pool_max_mb);
  pool = Math.max(128, fdiv(pool, 128) * 128);
  const redisMax = clamp(fdiv(m * k.redis_maxmemory_pct, 100), k.redis_maxmemory_min_mb, k.redis_maxmemory_max_mb);
  const redisBudget = cdiv(redisMax * 5, 4);
  const fixed = reserved + pool + k.mariadb_overhead_mb + redisBudget + k.opcache_mb + k.fpm_master_mb;
  const phpBudget = m - fixed;

  const totalWeight = sites.reduce((a, s) => a + s.weight, 0);
  const floorMb = sites.reduce((a, s) => a + s.min_children * s.worker_mb, 0);
  if (phpBudget < floorMb) {
    throw new PlanError(
      `${m} MB RAM leaves ${phpBudget} MB for PHP-FPM but the minimum pools need ${floorMb} MB; ` +
        'add RAM, drop sites or lower worker_mb/min_children',
    );
  }

  const pools = [];
  let childrenTotal = 0;
  let phpWorst = 0;
  for (const s of sites) {
    const share = fdiv(phpBudget * s.weight, totalWeight);
    const raw = fdiv(share, s.worker_mb);
    const children = clamp(raw, s.min_children, s.max_children_cap);
    const entry = {
      name: s.name,
      weight: s.weight,
      worker_mb: s.worker_mb,
      share_mb: share,
      pm: s.pm,
      max_children: children,
      limited_by: raw < s.min_children ? 'min_children' : raw > s.max_children_cap ? 'max_children_cap' : 'memory',
      worst_case_mb: children * s.worker_mb,
    };
    if (s.pm === 'dynamic') Object.assign(entry, pmSpares(children));
    pools.push(entry);
    childrenTotal += children;
    phpWorst += entry.worst_case_mb;
  }
  if (phpWorst > phpBudget) {
    throw new PlanError(
      `pools need ${phpWorst} MB at full load but the PHP-FPM budget is ${phpBudget} MB; lower min_children or worker_mb`,
    );
  }
  const worstTotal = fixed - reserved + phpWorst;
  return {
    memory_mb: m,
    reserved_os_mb: reserved,
    mariadb: {
      buffer_pool_mb: pool,
      overhead_mb: k.mariadb_overhead_mb,
      max_connections: childrenTotal + k.mariadb_connection_headroom,
    },
    redis: { maxmemory_mb: redisMax, budget_mb: redisBudget },
    php: {
      opcache_mb: k.opcache_mb,
      master_mb: k.fpm_master_mb,
      budget_mb: phpBudget,
      worst_case_mb: phpWorst,
      max_children_total: childrenTotal,
      pools,
    },
    worst_case_total_mb: worstTotal,
    headroom_mb: m - reserved - worstTotal,
  };
}

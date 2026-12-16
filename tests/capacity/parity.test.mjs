// JS calculator parity with the Ansible filter: node --test tests/capacity/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { capacityPlan, pmSpares, PlanError } from '../../site/js/capacity.js';

const cases = JSON.parse(readFileSync(new URL('./cases.json', import.meta.url)));

for (const c of cases) {
  test(`golden: ${c.id}`, () => {
    if (c.error) {
      assert.throws(() => capacityPlan(c.sites, c.memory_mb, c.knobs), (e) => e instanceof PlanError && e.message === c.error);
    } else {
      assert.deepEqual(capacityPlan(c.sites, c.memory_mb, c.knobs), c.expect);
    }
  });
}

test('pm spares satisfy php-fpm checks for 1..1024', () => {
  for (let n = 1; n <= 1024; n++) {
    const s = pmSpares(n);
    assert.ok(1 <= s.min_spare_servers && s.min_spare_servers <= s.start_servers);
    assert.ok(s.start_servers <= s.max_spare_servers && s.max_spare_servers <= n, `n=${n}`);
  }
});

test('an empty site list is rejected', () => {
  for (const sites of [[], null, 'blog']) {
    assert.throws(
      () => capacityPlan(sites, 4096),
      (e) => e instanceof PlanError && e.message === 'sites must be a non-empty list',
    );
  }
});

test('malformed site and knob input is rejected', () => {
  const good = { name: 'blog', weight: 1, worker_mb: 64, pm: 'ondemand', min_children: 2, max_children_cap: 64 };
  for (const sites of [
    [null],
    [{}],
    [{ ...good, weight: 0 }],
    [{ ...good, weight: '1' }],
    [{ ...good, worker_mb: true }],
    [{ ...good, pm: 'adaptive' }],
    [{ ...good, min_children: 4, max_children_cap: 2 }],
  ]) {
    assert.throws(() => capacityPlan(sites, 4096), (e) => e instanceof PlanError);
  }
  for (const knobs of [{ opcache_mb: '128' }, { opcache_mb: true }]) {
    assert.throws(
      () => capacityPlan([good], 4096, knobs),
      (e) => e instanceof PlanError && e.message.startsWith('knob opcache_mb'),
    );
  }
  for (const knobs of ['opcache_mb=128', ['opcache_mb', 128], 128]) {
    assert.throws(
      () => capacityPlan([good], 4096, knobs),
      (e) => e instanceof PlanError && e.message === 'knobs must be a mapping',
    );
  }
});

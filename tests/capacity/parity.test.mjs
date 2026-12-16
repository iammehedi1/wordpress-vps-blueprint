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

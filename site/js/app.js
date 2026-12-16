// Capacity calculator: the same integer arithmetic as the Ansible filter (see capacity.js).
import { capacityPlan, PlanError, PLAN_DEFAULTS } from './capacity.js';

const form = document.getElementById('calc');
const rowsEl = document.getElementById('site-rows');
const statusEl = document.getElementById('calc-status');
const barEl = document.getElementById('membar');
const detailEl = document.getElementById('bar-detail');
const legendEl = document.getElementById('legend');
const poolsEl = document.getElementById('pools-out');
const ciPlanEl = document.getElementById('ci-plan');
const MAX_SITES = 12;
const PM = ['ondemand', 'dynamic', 'static'];
const SITE_DEFAULTS = { weight: 1, worker_mb: 64, pm: 'ondemand', min_children: 2, max_children_cap: 64 };
const fmt = new Intl.NumberFormat('en');

const ciPlan = ciPlanEl ? JSON.parse(ciPlanEl.textContent) : null;
const ciSites = ciPlan
  ? ciPlan.php.pools.map((p) => ({ ...SITE_DEFAULTS, name: p.name, weight: p.weight, worker_mb: p.worker_mb, pm: p.pm }))
  : [{ ...SITE_DEFAULTS, name: 'blog' }];
const ciMemory = ciPlan ? ciPlan.memory_mb : 4096;

const el = (tag, attrs = {}, text) => {
  const n = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) n.setAttribute(k, v);
  if (text !== undefined) n.textContent = text;
  return n;
};

let rowSeq = 0;
function addRow(site) {
  const id = `s${rowSeq++}`;
  const tr = el('tr');
  const num = (key, min, max, label) => {
    const td = el('td');
    const input = el('input', { type: 'number', inputmode: 'numeric', min, max, step: 1, name: key, 'aria-label': `${label}, ${site.name}`, id: `${id}-${key}` });
    input.value = site[key];
    td.append(input);
    return td;
  };
  const nameTd = el('td');
  const name = el('input', { type: 'text', name: 'name', 'aria-label': 'Site name', maxlength: 16, spellcheck: 'false', autocomplete: 'off' });
  name.value = site.name;
  nameTd.append(name);
  const pmTd = el('td');
  const pm = el('select', { name: 'pm', 'aria-label': `Process manager, ${site.name}` });
  for (const m of PM) {
    const o = el('option', { value: m }, m);
    if (m === site.pm) o.selected = true;
    pm.append(o);
  }
  pmTd.append(pm);
  const rmTd = el('td');
  const rm = el('button', { type: 'button', class: 'remove', 'aria-label': `Remove ${site.name}` }, 'Remove');
  rm.addEventListener('click', () => {
    if (rowsEl.rows.length > 1) {
      tr.remove();
      update();
    }
  });
  rmTd.append(rm);
  tr.append(nameTd, num('weight', 1, 100, 'Weight'), num('worker_mb', 16, 2048, 'Worker MB'), pmTd,
    num('min_children', 1, 64, 'Min children'), num('max_children_cap', 1, 1024, 'Max children cap'), rmTd);
  rowsEl.append(tr);
}

function readSites() {
  const errors = [];
  const names = new Set();
  const sites = [...rowsEl.rows].map((tr, i) => {
    const get = (n) => tr.querySelector(`[name="${n}"]`);
    const s = { name: get('name').value.trim() || `site${i + 1}`, pm: get('pm').value };
    for (const [k, lo, hi] of [['weight', 1, 100], ['worker_mb', 16, 2048], ['min_children', 1, 64], ['max_children_cap', 1, 1024]]) {
      const input = get(k);
      const v = Number(input.value);
      const bad = !Number.isInteger(v) || v < lo || v > hi;
      input.setAttribute('aria-invalid', bad ? 'true' : 'false');
      if (bad) errors.push(`${s.name}: ${k.replace(/_/g, ' ')} must be a whole number from ${lo} to ${hi}`);
      s[k] = v;
    }
    if (s.max_children_cap < s.min_children) errors.push(`${s.name}: cap is below min`);
    if (names.has(s.name)) errors.push(`${s.name}: duplicate site name`);
    names.add(s.name);
    return s;
  });
  return { sites, errors };
}

function readKnobs() {
  const knobs = {};
  const errors = [];
  for (const input of form.querySelectorAll('.knobs input')) {
    const v = Number(input.value);
    const bad = !Number.isInteger(v) || v < Number(input.min) || v > Number(input.max);
    input.setAttribute('aria-invalid', bad ? 'true' : 'false');
    if (bad) errors.push(`${input.parentElement.firstChild.textContent.trim()} must be ${input.min} to ${input.max}`);
    else knobs[input.name] = v;
  }
  return { knobs, errors };
}

const SEGMENTS = [
  ['os', 'OS reserve', (p) => p.reserved_os_mb],
  ['innodb', 'InnoDB buffer pool', (p) => p.mariadb.buffer_pool_mb],
  ['mariadb', 'MariaDB other', (p) => p.mariadb.overhead_mb],
  ['redis', 'Redis', (p) => p.redis.budget_mb],
  ['opcache', 'OPcache + FPM master', (p) => p.php.opcache_mb + p.php.master_mb],
  ['php', 'PHP-FPM pools, all busy', (p) => p.php.worst_case_mb],
  ['free', 'Headroom', (p) => p.headroom_mb],
];

function renderBar(plan) {
  barEl.replaceChildren();
  legendEl.replaceChildren();
  const total = plan.memory_mb;
  for (const [key, label, pick] of SEGMENTS) {
    const mb = pick(plan);
    const share = (mb / total) * 100;
    const pct = share >= 1 ? Math.round(share) : share > 0 ? '<1' : 0;
    const text = `${label}: ${fmt.format(mb)} MB, ${pct}% of RAM`;
    if (mb > 0) {
      const seg = el('span', { class: `seg seg-${key}`, tabindex: '0', role: 'img', 'aria-label': text, title: text });
      seg.style.flexGrow = String(mb);
      if (share >= 7) seg.append(el('span', { class: 'seg-label', 'aria-hidden': 'true' }, `${pct}%`));
      const show = () => { detailEl.textContent = text; };
      seg.addEventListener('mouseenter', show);
      seg.addEventListener('focus', show);
      barEl.append(seg);
    }
    const li = el('li');
    li.append(el('span', { class: `sw seg-${key}`, 'aria-hidden': 'true' }), document.createTextNode(`${label} `), el('span', { class: 'mb' }, `${fmt.format(mb)} MB`));
    legendEl.append(li);
  }
  barEl.setAttribute('aria-label', `RAM split for ${fmt.format(total)} MB`);
  detailEl.textContent = 'Hover or focus a block for its size.';
}

function renderPools(plan) {
  const table = el('table');
  table.append(el('caption', {}, 'Planned pools'));
  const head = el('tr');
  for (const [h, num] of [['Pool'], ['Share MB', 1], ['pm'], ['max_children', 1], ['Spares (start/min/max)'], ['All busy MB', 1], ['Limited by']]) {
    head.append(el('th', num ? { scope: 'col', class: 'num' } : { scope: 'col' }, h));
  }
  const thead = el('thead');
  thead.append(head);
  const tbody = el('tbody');
  for (const p of plan.php.pools) {
    const tr = el('tr');
    const cells = [
      [p.name], [fmt.format(p.share_mb), 1], [p.pm], [String(p.max_children), 1],
      [p.pm === 'dynamic' ? `${p.start_servers} / ${p.min_spare_servers} / ${p.max_spare_servers}` : 'none'],
      [fmt.format(p.worst_case_mb), 1], [p.limited_by.replace(/_/g, ' ')],
    ];
    for (const [v, num] of cells) tr.append(el('td', num ? { class: 'num' } : {}, v));
    tbody.append(tr);
  }
  table.append(thead, tbody);
  const wrap = el('div', { class: 'table-scroll', tabindex: '0', role: 'region', 'aria-label': 'Planned pools' });
  wrap.append(table);
  const extra = el('p', { class: 'label' },
    `MariaDB: innodb_buffer_pool_size = ${plan.mariadb.buffer_pool_mb}M, max_connections = ${plan.mariadb.max_connections}. ` +
    `Redis: maxmemory ${plan.redis.maxmemory_mb}mb.`);
  poolsEl.replaceChildren(wrap, extra);
}

// Key order differs between Python's json and JS objects, so compare structurally.
const same = (a, b) => {
  if (a === b) return true;
  if (typeof a !== 'object' || typeof b !== 'object' || a === null || b === null) return false;
  const ka = Object.keys(a);
  return ka.length === Object.keys(b).length && ka.every((k) => same(a[k], b[k]));
};

function update() {
  const mem = Number(form.mem.value);
  const memBad = !Number.isInteger(mem) || mem < 512 || mem > 1048576;
  form.mem.setAttribute('aria-invalid', memBad ? 'true' : 'false');
  const { sites, errors } = readSites();
  const k = readKnobs();
  const problems = [...(memBad ? ['Host RAM must be a whole number of MB, at least 512'] : []), ...errors, ...k.errors];
  for (const b of form.querySelectorAll('.presets button')) b.setAttribute('aria-pressed', String(Number(b.dataset.mem) === mem));
  form.querySelector('#add-site').disabled = rowsEl.rows.length >= MAX_SITES;
  for (const b of rowsEl.querySelectorAll('.remove')) b.disabled = rowsEl.rows.length <= 1;
  statusEl.classList.remove('is-ok', 'is-error');
  if (problems.length) {
    statusEl.classList.add('is-error');
    statusEl.textContent = `Fix the input: ${problems[0]}.`;
    return;
  }
  try {
    const plan = capacityPlan(sites, mem, { ...PLAN_DEFAULTS, ...k.knobs });
    statusEl.classList.add('is-ok');
    const matchesCi = ciPlan && same(plan, ciPlan);
    statusEl.textContent = `Fits. All pools busy at once use ${fmt.format(plan.worst_case_total_mb + plan.reserved_os_mb)} of ${fmt.format(mem)} MB, ` +
      `${fmt.format(plan.headroom_mb)} MB headroom, ${plan.php.max_children_total} PHP workers in total.` +
      (matchesCi ? ' Identical to the plan the CI host recorded.' : '');
    barEl.hidden = false;
    renderBar(plan);
    renderPools(plan);
  } catch (e) {
    if (!(e instanceof PlanError)) throw e;
    statusEl.classList.add('is-error');
    statusEl.textContent = `Does not fit, and the playbook would stop here: ${e.message}.`;
    barEl.hidden = true;
    barEl.replaceChildren();
    legendEl.replaceChildren();
    detailEl.textContent = '';
    poolsEl.replaceChildren();
  }
}

function reset() {
  rowsEl.replaceChildren();
  ciSites.forEach(addRow);
  form.mem.value = ciMemory;
  for (const input of form.querySelectorAll('.knobs input')) input.value = PLAN_DEFAULTS[input.name];
  update();
}

if (form) {
  form.addEventListener('input', update);
  form.addEventListener('submit', (e) => e.preventDefault());
  for (const b of form.querySelectorAll('.presets button')) {
    b.addEventListener('click', () => { form.mem.value = b.dataset.mem; update(); });
  }
  document.getElementById('add-site').addEventListener('click', () => {
    if (rowsEl.rows.length >= MAX_SITES) return;
    addRow({ ...SITE_DEFAULTS, name: `site${rowsEl.rows.length + 1}` });
    update();
    rowsEl.rows[rowsEl.rows.length - 1].querySelector('input').focus();
  });
  document.getElementById('reset').addEventListener('click', reset);
  reset();
}

/* MARS status page: loads data/summary.json, data/crates.txt and data/errors.json, searches them in the
   browser and fetches data/shards/<n>.json on demand. No dependencies. */
'use strict';

const REPO = 'https://github.com/nix-dyn-drv/mars';
const STATUS = { p: 'pass', f: 'failed', n: 'not built', u: 'unbuilt' };
// reproducibility of a shard's closure, from the build service that checks every derivation it
// builds (a second build on the same machine, compared byte for byte); summary.json row index 7
const REPRO_STATE = {
  checked: 'checked', pending: 'the build service has not built this commit yet',
  none: 'no verdict: the build service does not cover this shard', error: 'the build service could not be asked',
};
const VERDICT = { Reproducible: 'p', NonReproducible: 'f', Inconclusive: 'n' };
const MAX_ROWS = 400;

const state = { summary: null, crates: [], errors: [], byName: new Map(), shardCache: new Map(), filter: '', q: '' };

/* ---------- data ---------- */

// one line per crate: name TAB version:shard:status:failedIn|...
function parseCrates(text) {
  const out = [];
  let start = 0;
  while (start < text.length) {
    let end = text.indexOf('\n', start);
    if (end < 0) end = text.length;
    const line = text.slice(start, end);
    start = end + 1;
    if (!line) continue;
    const tab = line.indexOf('\t');
    const name = line.slice(0, tab);
    const versions = line.slice(tab + 1).split('|').map((e) => {
      const p = e.split(':');
      return { v: p[0], s: p[1], c: p[2], x: +p[3] || 0 };
    });
    out.push({ name, lname: name.toLowerCase(), versions });
  }
  return out;
}

// status counts of a crate's versions and whether any version failed anywhere
function crateStats(c) {
  const n = { p: 0, f: 0, n: 0, u: 0, x: 0 };
  for (const v of c.versions) { n[v.c]++; if (v.x) n.x++; }
  return n;
}

function matchesFilter(c, f) {
  if (!f) return true;
  const n = crateStats(c);
  if (f === 'fail') return n.f > 0 || n.x > 0;
  if (f === 'pass') return n.p > 0;
  return n[f] > 0;
}

function shardMatchesFilter(st, f) {
  if (!f) return true;
  if (f === 'fail' || f === 'pass') return st === f;
  if (f === 'u') return st === 'unbuilt';
  return f === 'n' ? st === 'fail' : true;
}

// rank: exact 0, prefix 1, substring 2; results sorted by rank then name length
function searchCrates(crates, q, filter, limit) {
  const lq = q.toLowerCase();
  const hits = [];
  for (const c of crates) {
    const i = c.lname.indexOf(lq);
    if (i < 0) continue;
    if (!matchesFilter(c, filter)) continue;
    hits.push([c.lname === lq ? 0 : i === 0 ? 1 : 2, c.name.length, c]);
  }
  hits.sort((a, b) => a[0] - b[0] || a[1] - b[1] || (a[2].name < b[2].name ? -1 : 1));
  return { total: hits.length, items: hits.slice(0, limit).map((h) => h[2]) };
}

function searchErrors(errors, q, limit) {
  const lq = q.toLowerCase();
  const hits = errors.filter((e) =>
    e.summary.toLowerCase().includes(lq) || e.drv.toLowerCase().includes(lq) || (e.reason || '').toLowerCase().includes(lq));
  return { total: hits.length, items: hits.slice(0, limit) };
}

function compareVersions(a, b) {
  // newest first; numeric components compare as numbers, a pre-release sorts below its release
  const pa = a.split(/[.+-]/), pb = b.split(/[.+-]/);
  for (let i = 0; i < Math.max(pa.length, pb.length); i++) {
    const x = pa[i], y = pb[i];
    if (x === undefined) return a.includes('-') && !b.includes('-') ? 1 : -1;
    if (y === undefined) return b.includes('-') && !a.includes('-') ? -1 : 1;
    const nx = /^\d+$/.test(x), ny = /^\d+$/.test(y);
    if (nx && ny) { if (+x !== +y) return +y - +x; }
    else if (nx !== ny) return nx ? -1 : 1;
    else if (x !== y) return x < y ? 1 : -1;
  }
  return 0;
}

/* ---------- dom ---------- */

function h(tag, attrs, ...children) {
  const el = document.createElement(tag);
  if (attrs) for (const [k, v] of Object.entries(attrs)) {
    if (k === 'class') el.className = v;
    else if (k === 'onclick') el.addEventListener('click', v);
    else if (v !== null && v !== undefined) el.setAttribute(k, v);
  }
  for (const c of children.flat()) {
    if (c === null || c === undefined) continue;
    el.append(c instanceof Node ? c : document.createTextNode(String(c)));
  }
  return el;
}
const $ = (id) => document.getElementById(id);
const badge = (code) => h('span', { class: `st st-${code}` }, STATUS[code] || code);
const shardLink = (s) => h('a', { href: `#shard=${s}` }, `#${s}`);
const crateLink = (name) => h('a', { href: `#crate=${encodeURIComponent(name)}` }, name);
const runLink = (run) => run ? h('a', { href: `${REPO}/actions/runs/${run}` }, run) : '';

// `R / N / U` (reproducible / non-reproducible / unchecked) for a checked shard, red when any
// derivation differed; the other states in grey (error in yellow)
function reproBadge(d) {
  const [state, r, n, i, u] = d || ['none', 0, 0, 0, 0];
  if (state !== 'checked') return h('span', { class: `st ${state === 'error' ? 'st-n' : 'st-u'}`, title: REPRO_STATE[state] || state }, state === 'none' ? '—' : state);
  const title = `${r} reproducible / ${n} non-reproducible / ${u} unchecked` + (i ? ` / ${i} inconclusive` : '');
  return h('span', { class: `st repro ${n ? 'st-f' : r ? 'st-p' : 'st-u'}`, title }, `${r} / ${n} / ${u}`);
}

function setHash(params) {
  const p = new URLSearchParams();
  for (const [k, v] of Object.entries(params)) if (v) p.set(k, v);
  const s = p.toString();
  if (location.hash.slice(1) !== s) history.pushState(null, '', s ? `#${s}` : location.pathname + location.search);
}

/* ---------- views ---------- */

function renderHeader() {
  const s = state.summary;
  const t = s.totals;
  $('meta').replaceChildren(
    'commit ', h('a', { href: `${REPO}/commit/${s.commit}` }, (s.commit || '').slice(0, 10)),
    ' · ', s.run ? ['built by ', runLink(s.run), ' on ', s.run_date] : 'no build run yet',
    ' · page generated ', s.generated.replace('T', ' ').replace('Z', ' UTC'), ' · ', h('a', { href: REPO }, 'repository'));
  const tile = (label, parts) => h('div', { class: 'tile' }, label, ': ', parts.flatMap((p, i) => [i ? ' · ' : '', h('b', null, p[0]), ' ', p[1]]));
  $('totals').replaceChildren(
    tile('shards', [[t.shards.pass, 'pass'], [t.shards.fail, 'fail'], [t.shards.unbuilt, 'unbuilt']]),
    tile('crate versions', [[t.crates.p, 'pass'], [t.crates.f, 'failed'], [t.crates.n, 'not built'], [t.crates.u, 'unbuilt']]),
    tile('crates', [[t.crate_names, 'names'], [t.crate_versions, 'versions']]),
    tile('failures recorded', [[t.errors, '']]),
    t.determinism ? tile('reproducibility', [[t.determinism.checked, 'shards checked'], [t.determinism.shards_non_reproducible, 'with a difference'],
      [t.determinism.non_reproducible, 'derivations differ'], [t.determinism.pending, 'pending']]) : null);
}

function shardTable(entries) {
  const rows = entries.map(([s, e]) => h('tr', { class: 'row', onclick: () => (location.hash = `shard=${s}`) },
    h('td', { class: 'num' }, shardLink(s)),
    h('td', null, h('span', { class: `st st-${e[0]}` }, e[0])),
    h('td', { class: 'num' }, reproBadge(e[7])),
    h('td', { class: 'num' }, e[3]),
    h('td', { class: 'mono' }, e[4]),
    h('td', { class: 'summary', title: e[5] }, e[5]),
    h('td', { class: 'meta' }, e[2])));
  return h('table', null,
    h('thead', null, h('tr', null, h('th', { class: 'num' }, 'shard'), h('th', null, 'status'),
      h('th', { class: 'num', title: 'reproducible / non-reproducible / unchecked derivations in the closure' }, 'reproducible'),
      h('th', { class: 'num' }, 'crates'), h('th', null, 'failed derivation'), h('th', null, 'error'), h('th', null, 'built'))),
    h('tbody', null, rows));
}

function crateTable(items) {
  const rows = items.map((c) => {
    const n = crateStats(c);
    return h('tr', { class: 'row', onclick: () => (location.hash = `crate=${encodeURIComponent(c.name)}`) },
      h('td', { class: 'mono' }, crateLink(c.name)),
      h('td', { class: 'num' }, c.versions.length),
      h('td', { class: 'counts' },
        n.p ? h('span', { class: 'st st-p' }, `${n.p} pass`) : null,
        n.f ? h('span', { class: 'st st-f' }, `${n.f} failed`) : null,
        n.n ? h('span', { class: 'st st-n' }, `${n.n} not built`) : null,
        n.u ? h('span', { class: 'st st-u' }, `${n.u} unbuilt`) : null,
        n.x ? h('span', { class: 'meta' }, `${n.x} failed in other shards`) : null));
  });
  return h('table', null,
    h('thead', null, h('tr', null, h('th', null, 'crate'), h('th', { class: 'num' }, 'versions'), h('th', null, 'status of its versions'))),
    h('tbody', null, rows));
}

function errorTable(items) {
  const rows = items.map((e) => h('tr', { class: 'row', onclick: () => (location.hash = `shard=${e.shard}`) },
    h('td', { class: 'num' }, shardLink(e.shard)),
    h('td', { class: 'mono' }, e.drv),
    h('td', null, e.kind),
    h('td', { class: 'summary', title: e.summary }, e.summary)));
  return h('table', null,
    h('thead', null, h('tr', null, h('th', { class: 'num' }, 'shard'), h('th', null, 'derivation'), h('th', null, 'kind'), h('th', null, 'error'))),
    h('tbody', null, rows));
}

function renderResults() {
  const q = state.q.trim();
  const f = state.filter;
  const out = $('results');
  $('detail').hidden = true;
  out.hidden = false;
  const s = state.summary;
  const parts = [];
  if (!q) {
    const entries = Object.entries(s.shards).filter(([, e]) => shardMatchesFilter(e[0], f)).sort((a, b) => +a[0] - +b[0]);
    parts.push(h('h2', null, `${entries.length} shards`, f ? ` (${f === 'u' ? 'unbuilt' : f === 'n' ? 'failed' : f})` : ''),
      entries.length ? shardTable(entries) : h('p', { class: 'empty' }, 'nothing matches'));
    if (!state.crates.length) parts.push(h('p', { class: 'meta' }, 'crate search is available once the crate index has loaded'));
  } else {
    const digits = q.replace(/^#/, '');
    if (/^\d+$/.test(digits) && s.shards[digits]) {
      parts.push(h('h2', null, 'shard'), shardTable([[digits, s.shards[digits]]]));
    }
    if (state.crates.length) {
      const r = searchCrates(state.crates, q, f, MAX_ROWS);
      parts.push(h('h2', null, `${r.total} crates`, r.total > MAX_ROWS ? ` (first ${MAX_ROWS})` : ''),
        r.total ? crateTable(r.items) : h('p', { class: 'empty' }, 'no crate name contains that'));
    } else {
      parts.push(h('p', { class: 'meta' }, 'loading the crate index…'));
    }
    const e = searchErrors(state.errors, q, MAX_ROWS);
    if (e.total) parts.push(h('h2', null, `${e.total} failures mention it`, e.total > MAX_ROWS ? ` (first ${MAX_ROWS})` : ''), errorTable(e.items));
  }
  out.replaceChildren(...parts);
}

async function loadShard(n) {
  if (!state.shardCache.has(n)) {
    const r = await fetch(`data/shards/${n}.json`);
    if (!r.ok) throw new Error(`no data for shard ${n}`);
    state.shardCache.set(n, await r.json());
  }
  return state.shardCache.get(n);
}

async function renderShard(n) {
  const out = $('detail');
  $('results').hidden = true;
  out.hidden = false;
  out.replaceChildren(h('p', { class: 'meta' }, `loading shard ${n}…`));
  let d;
  try { d = await loadShard(n); } catch (e) { out.replaceChildren(h('p', { class: 'empty' }, String(e.message))); return; }
  const parts = [
    h('a', { class: 'back', href: '#' }, '← all shards'),
    h('h2', null, `shard #${n} `, h('span', { class: `st st-${d.status}` }, d.status)),
    h('dl', { class: 'kv' },
      h('dt', null, 'build'), h('dd', null, d.run ? [runLink(d.run), ' on ', d.date] : 'not built in this run'),
      h('dt', null, 'crates'), h('dd', null, `${d.crates.length} in its lock file`),
      h('dt', null, 'command'), h('dd', { class: 'mono' }, `nix build .#${n}`),
      h('dt', null, 'log'), h('dd', null, d.logged ? 'captured by this run' : 'none'),
      h('dt', null, 'reproducible'), h('dd', null, reproDetail(d.determinism))),
  ];
  if (d.determinism && d.determinism.builds.length) parts.push(reproTable(d.determinism.builds));
  for (const f of d.failures) {
    parts.push(h('h3', null, f.kind === 'crate' ? ['crate ', h('span', { class: 'mono' }, f.drv), ' failed'] : ['shard-level derivation ', h('span', { class: 'mono' }, f.drv), ' failed']),
      h('p', null, f.reason || f.message || ''),
      f.excerpt.length ? h('pre', { class: 'excerpt' }, f.excerpt.join('\n')) : h('p', { class: 'meta' }, 'no build output was captured'));
  }
  if (d.infra) parts.push(h('p', null, 'The build was cut short by the infrastructure (cancelled reservation, lost connection or timeout), not by a crate.'));
  for (const note of d.notes) parts.push(h('p', { class: 'mono' }, note));
  for (const line of d.header || []) parts.push(h('p', { class: 'meta' }, line));
  if (d.log) parts.push(h('details', null, h('summary', null, 'full log'), h('pre', null, d.log)));
  const crates = d.crates.map((c) => c);
  const order = { f: 0, n: 1, p: 1, u: 2 };
  crates.sort((a, b) => order[a[2]] - order[b[2]] || (a[0].toLowerCase() < b[0].toLowerCase() ? -1 : 1));
  const table = (items) => h('table', null,
    h('thead', null, h('tr', null, h('th', null, 'crate'), h('th', null, 'version'), h('th', null, 'status in this shard'))),
    h('tbody', null, items.map((c) => h('tr', null, h('td', { class: 'mono' }, crateLink(c[0])), h('td', { class: 'mono' }, c[1]), h('td', null, badge(c[2]))))));
  const list = h('div', null, table(crates.slice(0, MAX_ROWS)));
  parts.push(h('h3', null, `${crates.length} crates`));
  if (crates.length > MAX_ROWS) {
    const more = h('button', { class: 'more', onclick: () => { list.replaceChildren(table(crates)); more.remove(); } }, `show all ${crates.length}`);
    parts.push(more);
  }
  parts.push(list);
  out.replaceChildren(...parts);
}

// the kv line: counts for a checked shard, the state and its reason otherwise
function reproDetail(r) {
  if (!r) return 'no verdicts recorded by the run';
  const c = r.counts;
  if (r.state !== 'checked') return [h('span', { class: `st ${r.state === 'error' ? 'st-n' : 'st-u'}` }, r.state), ' ', r.message || REPRO_STATE[r.state] || ''];
  return [reproBadge([r.state, c.reproducible, c.non_reproducible, c.inconclusive, c.unchecked]),
    ` ${c.reproducible} reproducible, ${c.non_reproducible} non-reproducible, ${c.inconclusive} inconclusive, ${c.unchecked} unchecked`,
    ' (a second build on the same machine, compared byte for byte; the cached and failed derivations are unchecked)'];
}

// the checked derivations of the closure, the ones that differed first
function reproTable(builds) {
  const order = { NonReproducible: 0, Inconclusive: 1, Reproducible: 2 };
  const rows = builds.slice().sort((a, b) => (order[a.verdict] ?? 3) - (order[b.verdict] ?? 3) || (a.name < b.name ? -1 : 1))
    .map((b) => h('tr', null, h('td', { class: 'mono' }, b.name), h('td', null, h('span', { class: `st st-${VERDICT[b.verdict] || 'u'}` }, b.verdict)),
      h('td', { class: 'summary', title: b.message }, b.message)));
  return h('details', { class: 'repro-list' }, h('summary', null, `${builds.length} checked derivations`),
    h('table', null, h('thead', null, h('tr', null, h('th', null, 'derivation'), h('th', null, 'verdict'), h('th', null, 'what the check found'))), h('tbody', null, rows)));
}

function renderCrate(name) {
  const out = $('detail');
  $('results').hidden = true;
  out.hidden = false;
  const c = state.byName.get(name);
  if (!c) { out.replaceChildren(h('p', { class: 'empty' }, state.crates.length ? `no crate named ${name}` : 'loading the crate index…')); return; }
  const errs = new Map();
  for (const e of state.errors) if (e.drv.startsWith(name + '-')) errs.set(`${e.drv}@${e.shard}`, e);
  const versions = c.versions.slice().sort((a, b) => compareVersions(a.v, b.v));
  const rows = versions.map((v) => {
    const own = errs.get(`${name}-${v.v}@${v.s}`);
    const elsewhere = [...errs.values()].filter((e) => e.drv === `${name}-${v.v}` && e.shard !== v.s);
    return h('tr', null,
      h('td', { class: 'mono' }, v.v),
      h('td', null, shardLink(v.s)),
      h('td', null, badge(v.c)),
      h('td', { class: 'summary', title: own ? own.summary : '' }, own ? own.summary : ''),
      h('td', null, elsewhere.length ? elsewhere.flatMap((e, i) => [i ? ', ' : '', h('a', { href: `#shard=${e.shard}`, title: e.summary }, `#${e.shard}`)]) : ''));
  });
  const n = crateStats(c);
  out.replaceChildren(
    h('a', { class: 'back', href: '#' }, '← all shards'),
    h('h2', null, h('span', { class: 'mono' }, name), ' ',
      n.p ? h('span', { class: 'st st-p' }, `${n.p} pass`) : null, ' ',
      n.f ? h('span', { class: 'st st-f' }, `${n.f} failed`) : null, ' ',
      n.n ? h('span', { class: 'st st-n' }, `${n.n} not built`) : null, ' ',
      n.u ? h('span', { class: 'st st-u' }, `${n.u} unbuilt`) : null),
    h('p', { class: 'meta' }, h('a', { href: `https://crates.io/crates/${encodeURIComponent(name)}` }, 'crates.io'),
      ' · the shard column is the one shards/index.json names for that version; "failed elsewhere" lists other shards whose build failed on this exact version'),
    h('table', null,
      h('thead', null, h('tr', null, h('th', null, 'version'), h('th', null, 'shard'), h('th', null, 'status'), h('th', null, 'error'), h('th', null, 'failed elsewhere'))),
      h('tbody', null, rows)));
}

/* ---------- routing ---------- */

function route() {
  const p = new URLSearchParams(location.hash.slice(1));
  state.q = p.get('q') || '';
  state.filter = p.get('f') || '';
  if ($('q').value !== state.q) $('q').value = state.q;
  for (const b of $('filters').querySelectorAll('button')) b.classList.toggle('on', b.dataset.f === state.filter);
  if (!state.summary) return;
  if (p.get('shard')) renderShard(p.get('shard'));
  else if (p.get('crate')) renderCrate(p.get('crate'));
  else renderResults();
}

let timer = null;
function onInput() {
  clearTimeout(timer);
  timer = setTimeout(() => {
    state.q = $('q').value;
    setHash({ q: state.q, f: state.filter });
    renderResults();
  }, 120);
}

async function main() {
  $('q').addEventListener('input', onInput);
  $('filters').addEventListener('click', (ev) => {
    const b = ev.target.closest('button');
    if (!b) return;
    state.filter = b.dataset.f;
    setHash({ q: $('q').value, f: state.filter });
    route();
  });
  document.addEventListener('keydown', (ev) => {
    if (ev.key === '/' && document.activeElement !== $('q')) { ev.preventDefault(); $('q').focus(); $('q').select(); }
    if (ev.key === 'Escape' && document.activeElement === $('q')) $('q').blur();
  });
  window.addEventListener('hashchange', route);
  window.addEventListener('popstate', route);
  try {
    state.summary = await (await fetch('data/summary.json')).json();
  } catch (e) {
    $('meta').textContent = 'no data yet: the site has not been generated';
    return;
  }
  renderHeader();
  route();
  $('loadstate').textContent = 'loading the crate index…';
  const [cratesText, errors] = await Promise.all([
    fetch('data/crates.txt').then((r) => r.text()),
    fetch('data/errors.json').then((r) => r.json()),
  ]);
  state.crates = parseCrates(cratesText);
  state.errors = errors;
  state.byName = new Map(state.crates.map((c) => [c.name, c]));
  $('loadstate').textContent = `${state.crates.length} crates indexed`;
  route();
}

if (typeof module !== 'undefined') {
  module.exports = { parseCrates, searchCrates, searchErrors, compareVersions, crateStats, matchesFilter, shardMatchesFilter };
} else {
  main();
}

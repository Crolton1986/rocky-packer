'use strict';

/* ---------- helpers ---------- */
const $ = (sel, root = document) => root.querySelector(sel);
const $$ = (sel, root = document) => [...root.querySelectorAll(sel)];
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

async function api(method, path, body) {
  const opt = { method, headers: {} };
  if (method !== 'GET') {
    opt.headers['X-Image-Ui'] = '1';
    opt.headers['Content-Type'] = 'application/json';
    opt.body = JSON.stringify(body ?? {});
  }
  const res = await fetch(path, opt);
  let data = null;
  try { data = await res.json(); } catch { /* empty body */ }
  if (!res.ok) throw new Error(data?.error || `Request failed (HTTP ${res.status})`);
  return data;
}

let toastTimer;
function toast(msg, bad = false) {
  const t = $('#toast');
  t.textContent = msg;
  t.className = bad ? 'bad' : '';
  t.hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { t.hidden = true; }, bad ? 9000 : 3500);
}

const whenFmt = new Intl.DateTimeFormat('en-US', { month: 'short', day: 'numeric', year: 'numeric', hour: 'numeric', minute: '2-digit' });
const fmtWhen = (v) => (v ? whenFmt.format(new Date(v)) : '');
/* run ids look like 20261204-101500 or 20261204-101500-ui */
function fmtRunId(id) {
  const m = /^(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})/.exec(id);
  return m ? `${m[1]}-${m[2]}-${m[3]} ${m[4]}:${m[5]}` : id;
}

/* ---------- state ---------- */
const state = { status: null, pc: localStorage.getItem('pc') || '', run: null, logOffset: 0, logTimer: null };
const pcs = () => state.status?.pcs ?? [];
const currentPc = () => pcs().find((p) => p.id === state.pc);

/* ---------- top: tabs, Prism Central picker, build pill ---------- */
function showTab() {
  const tab = (location.hash || '#images').slice(1);
  $$('.view').forEach((v) => { v.hidden = v.id !== `view-${tab}`; });
  $$('.tabs a').forEach((a) => a.classList.toggle('active', a.dataset.tab === tab));
  $('#pcbar').hidden = tab === 'settings' || tab === 'history';
  refreshTab(tab);
}

function refreshTab(tab = (location.hash || '#images').slice(1)) {
  if (tab === 'images') loadImages();
  else if (tab === 'builds') loadRuns();
  else if (tab === 'history') loadAudit();
  else if (tab === 'settings') renderSettings();
}

function renderPcBar() {
  const bar = $('#pcbar');
  if (!pcs().length) {
    bar.innerHTML = '<p class="hint">No Prism Central yet. <a href="#settings">Add one on Settings.</a></p>';
    return;
  }
  if (!currentPc()) state.pc = pcs()[0].id;
  bar.innerHTML = pcs().map((p) => `<button type="button" class="chip${p.id === state.pc ? ' on' : ''}" data-pc="${esc(p.id)}" title="${esc(p.endpoint || '')}">${esc(p.name)}</button>`).join('');
  $$('.pc-name').forEach((e) => { e.textContent = currentPc()?.name ?? ''; });
}

function renderBuildPill() {
  const b = state.status?.build;
  const pill = $('#build-pill');
  const running = !!b?.running;
  pill.hidden = !running;
  if (running) {
    const pc = pcs().find((p) => p.id === b.pcId);
    pill.innerHTML = `<span class="dot"></span>Building on ${esc(pc?.name ?? b.pcId)}`;
  }
  $('#build-start').disabled = running;
}

async function loadStatus() {
  try {
    state.status = await api('GET', '/api/status');
    renderPcBar();
    renderBuildPill();
  } catch (e) { toast(e.message, true); }
}

/* ---------- Images ---------- */
const badge = (s) => `<span class="badge ${esc(s)}">${esc(s)}</span>`;

async function loadImages() {
  const box = $('#streams');
  if (!currentPc()) { box.innerHTML = ''; return; }
  box.innerHTML = '<p class="hint">Asking Prism Central…</p>';
  try {
    const data = await api('GET', `/api/pcs/${encodeURIComponent(state.pc)}/images`);
    if (!data.streams.length) {
      box.innerHTML = '<div class="panel"><p class="hint">No image has been promoted on this Prism Central yet. The first build that passes verify shows up here.</p></div>';
      return;
    }
    box.innerHTML = data.streams.map((s) => {
      const latest = s.images.find((i) => i.state === 'latest');
      const rows = s.images.map((i) => `
        <tr class="${esc(i.state)}">
          <td>${badge(i.state)}</td>
          <td class="mono">${esc(i.name)}</td>
          <td>${esc(fmtWhen(i.created))}</td>
          <td class="act">${i.state === 'revoked' ? `<button class="btn small" data-promote="${esc(i.name)}" data-stream="${esc(s.stream)}">Make latest again</button>` : ''}</td>
        </tr>`).join('');
      return `
        <div class="panel stream">
          <div class="stream-head">
            <div><h2 class="mono">${esc(s.stream)}</h2>
              <p class="latest-line">${latest ? `Latest: <span class="mono">${esc(latest.name)}</span>` : '<span class="warn">No image is tagged latest</span>'}</p></div>
            <button class="btn danger" data-rollback="${esc(s.stream)}" ${latest ? '' : 'disabled'}>Roll back</button>
          </div>
          <table class="images"><thead><tr><th>State</th><th>Image</th><th>Created</th><th></th></tr></thead><tbody>${rows}</tbody></table>
        </div>`;
    }).join('');
  } catch (e) { box.innerHTML = `<div class="panel"><p class="error">${esc(e.message)}</p></div>`; }
}

async function rollback(stream) {
  const pc = currentPc();
  if (!confirm(`Roll back ${stream} on ${pc.name}?\n\nThe latest image is marked revoked (kept for troubleshooting) and the newest verified image before it becomes latest.`)) return;
  try {
    const r = await api('POST', `/api/pcs/${encodeURIComponent(state.pc)}/rollback`, { stream });
    toast(`${r.result.Latest} is latest. ${r.result.Revoked} is revoked.`);
  } catch (e) { toast(e.message, true); }
  loadImages();
}

async function promoteAgain(stream, name) {
  if (!confirm(`Make ${name} latest again?\n\nIt was revoked by a rollback. Only do this if the problem turned out not to be the image.`)) return;
  try {
    await api('POST', `/api/pcs/${encodeURIComponent(state.pc)}/promote`, { stream, name, force: true });
    toast(`${name} is latest again.`);
  } catch (e) { toast(e.message, true); }
  loadImages();
}

async function startBuild(ev) {
  ev.preventDefault();
  const f = ev.target;
  const pc = currentPc();
  if (!pc) return;
  try {
    const b = await api('POST', '/api/builds', {
      pcId: pc.id, cisLevel: Number(f.cisLevel.value), noPromote: f.noPromote.checked, keepFailed: f.keepFailed.checked,
    });
    toast(`Build started on ${pc.name}.`);
    await loadStatus();
    state.run = b.runId;
    location.hash = '#builds';
  } catch (e) { toast(e.message, true); }
}

/* ---------- Builds ---------- */
const resultBadge = (r) => `<span class="badge ${esc(r)}">${esc(r)}</span>`;

async function loadRuns() {
  const body = $('#runs');
  if (!currentPc()) { body.innerHTML = ''; return; }
  try {
    const data = await api('GET', `/api/pcs/${encodeURIComponent(state.pc)}/runs`);
    body.innerHTML = data.items.length ? data.items.map((r) => `
      <tr data-run="${esc(r.run_id)}" class="${r.run_id === state.run ? 'sel' : ''}">
        <td>${esc(r.started ? fmtWhen(r.started) : fmtRunId(r.run_id))}</td>
        <td>${resultBadge(r.result)}</td>
        <td class="mono">${esc(r.image_name || '')}</td>
        <td>${esc(r.promoted || '')}</td>
      </tr>`).join('') : '<tr><td colspan="4" class="hint">No runs on this Prism Central yet.</td></tr>';
    if (state.run && data.items.some((r) => r.run_id === state.run)) openRun(state.run);
  } catch (e) { body.innerHTML = `<tr><td colspan="4" class="error">${esc(e.message)}</td></tr>`; }
}

async function openRun(id) {
  state.run = id;
  $$('#runs tr').forEach((tr) => tr.classList.toggle('sel', tr.dataset.run === id));
  clearTimeout(state.logTimer);
  const box = $('#run-detail');
  try {
    const d = await api('GET', `/api/pcs/${encodeURIComponent(state.pc)}/runs/${encodeURIComponent(id)}`);
    const r = d.run;
    const fields = [['Result', r.result ? resultBadge(r.result) : resultBadge('running')], ['Image', r.image_name], ['Stream', r.image_stream],
      ['Verify', r.verify], ['Promoted', r.promoted], ['Deleted', r.deleted], ['Stopped while', r.failed_step],
      ['Started', fmtWhen(r.started)], ['Finished', fmtWhen(r.finished)]]
      .filter(([, v]) => v).map(([k, v]) => `<dt>${esc(k)}</dt><dd>${k === 'Result' ? v : esc(v)}</dd>`).join('');
    const checks = Object.entries(d.checks).map(([c, t]) => `<details><summary>Checks on ${esc(c)}</summary><pre>${esc(t)}</pre></details>`).join('');
    box.innerHTML = `<h2>Run of ${esc(r.started ? fmtWhen(r.started) : fmtRunId(id))}</h2><dl class="facts">${fields}</dl>${checks}
      <h3>Log</h3><pre class="log" id="log"></pre>`;
    state.logOffset = 0;
    followLog(id, !r.result);
  } catch (e) { box.innerHTML = `<p class="error">${esc(e.message)}</p>`; }
}

async function followLog(id, running) {
  if (state.run !== id) return;
  try {
    const l = await api('GET', `/api/pcs/${encodeURIComponent(state.pc)}/runs/${encodeURIComponent(id)}/log?offset=${state.logOffset}`);
    const pre = $('#log');
    if (!pre) return;
    const atEnd = pre.scrollTop + pre.clientHeight >= pre.scrollHeight - 20;
    pre.textContent += l.text;
    state.logOffset = l.offset;
    if (atEnd) pre.scrollTop = pre.scrollHeight;
  } catch { /* keep trying while it runs */ }
  if (running) {
    state.logTimer = setTimeout(async () => {
      await loadStatus();
      const b = state.status?.build;
      if (b?.running && b.runId === id) followLog(id, true);
      else { loadRuns(); }
    }, 2000);
  }
}

/* ---------- History ---------- */
async function loadAudit() {
  try {
    const data = await api('GET', '/api/audit');
    const name = (id) => pcs().find((p) => p.id === id)?.name ?? id ?? '';
    $('#audit').innerHTML = data.items.length ? data.items.map((a) => `
      <li><time>${esc(fmtWhen(a.time))}</time><span class="badge ev">${esc(a.event)}</span>
        <span class="who">${esc(name(a.pc))}</span><span>${esc(a.detail)}</span></li>`).join('')
      : '<li class="hint">Nothing yet.</li>';
  } catch (e) { toast(e.message, true); }
}

/* ---------- Settings ---------- */
function renderSettings() {
  $('#key-protection').textContent = state.status?.keys ?? '';
  $('#pcs').innerHTML = pcs().length ? pcs().map((p) => `
    <tr>
      <td>${esc(p.name)}</td>
      <td class="mono">${esc(p.endpoint || '')}</td>
      <td class="mono small">${esc(p.varFile)}${p.varFileOk ? '' : ' <span class="error">missing</span>'}</td>
      <td>${p.hasKey ? 'saved' : '<span class="error">none</span>'}</td>
      <td class="act">
        <button class="btn small" data-test="${esc(p.id)}">Test</button>
        <button class="btn small" data-edit="${esc(p.id)}">Edit</button>
        <button class="btn small danger" data-remove="${esc(p.id)}">Remove</button>
      </td>
    </tr>`).join('') : '<tr><td colspan="5" class="hint">None yet. Add one below.</td></tr>';
}

function editPc(id) {
  const p = pcs().find((x) => x.id === id);
  const f = $('#pc-form');
  f.id.value = p.id; f.name.value = p.name; f.varFile.value = p.varFile; f.apiKey.value = '';
  f.apiKey.placeholder = 'leave empty to keep the saved key';
  $('#pc-form-title').textContent = `Change ${p.name}`;
  $('#pc-cancel').hidden = false;
}
function resetPcForm() {
  const f = $('#pc-form');
  f.reset(); f.id.value = ''; f.apiKey.placeholder = 'paste the key';
  $('#pc-form-title').textContent = 'Add a Prism Central';
  $('#pc-cancel').hidden = true;
}

async function savePc(ev) {
  ev.preventDefault();
  const f = ev.target;
  const body = { name: f.name.value, varFile: f.varFile.value, apiKey: f.apiKey.value };
  try {
    const r = f.id.value ? await api('PUT', `/api/pcs/${encodeURIComponent(f.id.value)}`, body) : await api('POST', '/api/pcs', body);
    toast('Saved.');
    resetPcForm();
    if (!state.pc) state.pc = r.id;
    await loadStatus();
    renderSettings();
  } catch (e) { toast(e.message, true); }
}

async function testPc(id) {
  try {
    const r = await api('POST', `/api/pcs/${encodeURIComponent(id)}/test`);
    const n = r.result?.length ?? 0;
    toast(`Connected. ${n} stream${n === 1 ? '' : 's'} on this Prism Central.`);
  } catch (e) { toast(e.message, true); }
}

async function removePc(id) {
  const p = pcs().find((x) => x.id === id);
  if (!confirm(`Remove ${p.name} and its saved API key from this app? Nothing changes in Prism Central.`)) return;
  try { await api('DELETE', `/api/pcs/${encodeURIComponent(id)}`); toast('Removed.'); await loadStatus(); renderSettings(); }
  catch (e) { toast(e.message, true); }
}

/* ---------- wiring ---------- */
document.addEventListener('click', (ev) => {
  const t = ev.target.closest('button, tr[data-run]');
  if (!t) return;
  if (t.dataset.pc) { state.pc = t.dataset.pc; localStorage.setItem('pc', state.pc); state.run = null; renderPcBar(); refreshTab(); }
  else if (t.dataset.rollback) rollback(t.dataset.rollback);
  else if (t.dataset.promote) promoteAgain(t.dataset.stream, t.dataset.promote);
  else if (t.dataset.run) openRun(t.dataset.run);
  else if (t.dataset.test) testPc(t.dataset.test);
  else if (t.dataset.edit) editPc(t.dataset.edit);
  else if (t.dataset.remove) removePc(t.dataset.remove);
});
$('#build-form').addEventListener('submit', startBuild);
$('#pc-form').addEventListener('submit', savePc);
$('#pc-cancel').addEventListener('click', resetPcForm);
window.addEventListener('hashchange', showTab);
setInterval(loadStatus, 15000);

loadStatus().then(showTab);

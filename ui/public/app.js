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
const setups = () => state.status?.setups ?? [];
const currentPc = () => pcs().find((p) => p.id === state.pc);

/* ---------- top: tabs, Prism Central picker, build pill ---------- */
function showTab() {
  const tab = (location.hash || '#images').slice(1);
  $$('.view').forEach((v) => { v.hidden = v.id !== `view-${tab}`; });
  $$('.tabs a').forEach((a) => a.classList.toggle('active', a.dataset.tab === tab));
  $('#pcbar').hidden = tab === 'settings' || tab === 'history' || tab === 'setups';
  refreshTab(tab);
}

function refreshTab(tab = (location.hash || '#images').slice(1)) {
  if (tab === 'images') loadImages();
  else if (tab === 'builds') loadRuns();
  else if (tab === 'history') loadAudit();
  else if (tab === 'setups') renderSetups();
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
  renderBuildForm();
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
  renderBuildForm();
}

/* readiness of an environment, as a badge and a line of text */
const READY = {
  ready: ['ready', 'Ready'], warnings: ['warnings', 'Ready, with warnings'], notready: ['notready', 'Not ready'],
  unchecked: ['unchecked', 'Not checked'], nokey: ['notready', 'No API key'],
};
const readyBadge = (r) => { const [cls, txt] = READY[r?.state] ?? READY.unchecked; return `<span class="badge ${cls}">${esc(txt)}</span>`; };
const canBuild = (r) => ['ready', 'warnings', 'unchecked'].includes(r?.state);

function renderBuildForm() {
  const sel = $('#build-setup');
  const keep = sel.value || localStorage.getItem('setup') || '';
  const ok = setups().filter((x) => !x.error);
  sel.innerHTML = ok.length ? ok.map((x) => `<option value="${esc(x.name)}">${esc(x.name)}${x.stream === x.name ? '' : ` (stream ${esc(x.stream)})`}</option>`).join('')
    : '<option value="">No setups yet</option>';
  if (ok.some((x) => x.name === keep)) sel.value = keep;
  const pc = currentPc();
  const r = pc?.readiness;
  const line = $('#ready-line');
  if (!pc) line.innerHTML = '';
  else if (!ok.length) line.innerHTML = '<span class="warn">Create an image setup first.</span> <a href="#setups">Setups</a>';
  else if (r?.state === 'ready' || r?.state === 'warnings') line.innerHTML = `${readyBadge(r)} ${esc(pc.name)} checked ${esc(fmtWhen(r.checked))}.`;
  else if (r?.state === 'unchecked') line.innerHTML = `${readyBadge(r)} ${esc(r.detail || '')} Starting a build checks it first.`;
  else line.innerHTML = `${readyBadge(r)} ${esc(pc.name)} can't be built on until its check passes. <a href="#settings">See why on Settings</a>`;
  const running = !!state.status?.build?.running;
  $('#build-start').disabled = running || !pc || !ok.length || !canBuild(r);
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
        </tr>`).join('') || '<tr><td colspan="4" class="hint">No image has passed verify in this stream yet.</td></tr>';
      return `
        <div class="panel stream">
          <div class="stream-head">
            <div><h2 class="mono">${esc(s.stream)}</h2>
              <p class="latest-line">${latest ? `Latest: <span class="mono">${esc(latest.name)}</span>` : (s.images.length ? '<span class="warn">No image is tagged latest</span>' : 'Ready for its first image')}</p></div>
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
    localStorage.setItem('setup', f.setup.value);
    $('#build-start').disabled = true;
    const b = await api('POST', '/api/builds', {
      pcId: pc.id, setup: f.setup.value, noPromote: f.noPromote.checked, keepFailed: f.keepFailed.checked,
    });
    toast(`Build started on ${pc.name}.`);
    await loadStatus();
    state.run = b.runId;
    location.hash = '#builds';
  } catch (e) { toast(e.message, true); await loadStatus(); }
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

/* ---------- Setups ---------- */
function renderSetups() {
  const repo = state.status?.setupRepo;
  $('#setup-pull').hidden = !repo?.url;
  $('#setups').innerHTML = setups().length ? setups().map((x) => x.error ? `
    <tr><td></td><td class="mono">${esc(x.name)}</td><td colspan="5" class="error">${esc(x.error)}</td>
      <td class="act"><button class="btn small danger" data-setup-del="${esc(x.name)}">Delete</button></td></tr>` : `
    <tr>
      <td><input type="checkbox" class="setup-pick" value="${esc(x.name)}" aria-label="Select ${esc(x.name)}"></td>
      <td class="mono">${esc(x.name)}</td><td>${esc(distroLabel(x.distro))}</td><td class="mono">${esc(x.stream)}</td><td>${esc(x.cis_level)}</td>
      <td>${esc(x.disk_size_gb)} GB</td><td>${esc(x.description)}</td>
      <td class="act">
        <button class="btn small" data-setup-edit="${esc(x.name)}">Edit</button>
        <button class="btn small" data-setup-copy="${esc(x.name)}">Duplicate</button>
        ${repo?.url ? `<button class="btn small" data-setup-git="${esc(x.name)}">Send to git</button>` : ''}
        <button class="btn small danger" data-setup-del="${esc(x.name)}">Delete</button>
      </td>
    </tr>`).join('') : '<tr><td colspan="8" class="hint">No setups yet. "New setup" starts from the defaults (Rocky 10, CIS level 1).</td></tr>';
}

const distros = () => state.status?.distros ?? [];
const distroById = (id) => distros().find((d) => d.id === id);
const distroLabel = (id) => distroById(id)?.label ?? id;
// Distros without a build path yet are listed, but can't be picked.
function fillDistros(current) {
  $('#setup-distro').innerHTML = distros().map((d) =>
    `<option value="${esc(d.id)}" ${d.supported ? '' : 'disabled'} ${d.id === current ? 'selected' : ''}>${esc(d.label)}${d.supported ? '' : ' (not built yet)'}</option>`).join('');
  distroChanged();
}
// Stream and image name follow the distro while they still hold the previous distro's defaults.
function distroChanged() {
  const f = $('#setup-form');
  const now = distroById(f.distro.value);
  const before = distroById(f.dataset.distro);
  if (now && before && now !== before) {
    if (f.image_stream.value === before.stream) f.image_stream.value = now.stream;
    if (f.image_name.value === before.image_name) f.image_name.value = now.image_name;
  }
  f.dataset.distro = f.distro.value;
  $('#setup-mirror').placeholder = now?.mirror_of ? `empty uses the public repos; a mirror of ${now.mirror_of}` : 'empty uses the public repos';
}

function lvRow(r = { mount: '', size_gb: '', options: 'nodev,nosuid' }) {
  return `<tr><td><input class="lv-mount mono" value="${esc(r.mount)}" placeholder="/var/log" required></td>
    <td><input class="lv-size" type="number" min="1" value="${esc(r.size_gb)}" required></td>
    <td><input class="lv-opts mono" value="${esc(r.options)}"></td>
    <td class="act"><button class="btn small danger" type="button" data-lv-del>Remove</button></td></tr>`;
}
function setupSummary() {
  const f = $('#setup-form');
  const lv = $$('#lv-rows .lv-size').reduce((n, i) => n + (Number(i.value) || 0), 0);
  const stream = f.image_stream.value.replaceAll('{level}', f.cis_level.value);
  $('#setup-summary').textContent = `Images go to stream ${stream}. Disk needs about ${10 + lv} GB (10 GB root + ${lv} GB of filesystems); this setup has ${f.disk_size_gb.value || 0} GB.`;
}
function openSetup(data, oldName, title) {
  const f = $('#setup-form');
  f.hidden = false;
  f.oldName.value = oldName || '';
  for (const k of ['name', 'description', 'repo_mirror_url', 'image_stream', 'cis_level', 'image_name', 'boot_type', 'cpu', 'memory_mb', 'disk_size_gb']) f[k].value = data[k] ?? '';
  f.dataset.distro = '';
  fillDistros(data.distro || 'rocky10');
  f.enable_hooks.checked = !!data.enable_hooks;
  f.force_deregister.checked = !!data.force_deregister;
  $('#lv-rows').innerHTML = (data.lv_layout || []).map(lvRow).join('');
  $('#setup-form-title').textContent = title;
  setupSummary();
  f.scrollIntoView({ behavior: 'smooth', block: 'start' });
}
const setupByName = (n) => setups().find((x) => x.name === n);
function newSetup() { openSetup({ ...state.status.setupDefaults, name: '' }, '', 'New setup'); }

async function saveSetup(ev) {
  ev.preventDefault();
  const f = ev.target;
  const body = {
    name: f.name.value, description: f.description.value, distro: f.distro.value, repo_mirror_url: f.repo_mirror_url.value, image_stream: f.image_stream.value, cis_level: Number(f.cis_level.value),
    image_name: f.image_name.value, boot_type: f.boot_type.value, cpu: Number(f.cpu.value), memory_mb: Number(f.memory_mb.value),
    disk_size_gb: Number(f.disk_size_gb.value), enable_hooks: f.enable_hooks.checked, force_deregister: f.force_deregister.checked,
    lv_layout: $$('#lv-rows tr').map((tr) => ({ mount: $('.lv-mount', tr).value, size_gb: Number($('.lv-size', tr).value), options: $('.lv-opts', tr).value })),
  };
  try {
    const old = f.oldName.value;
    const r = old ? await api('PUT', `/api/setups/${encodeURIComponent(old)}`, body) : await api('POST', '/api/setups', body);
    toast(`Saved ${r.name}.`);
    f.hidden = true;
    await loadStatus();
    renderSetups();
  } catch (e) { toast(e.message, true); }
}

async function deleteSetup(name) {
  if (!confirm(`Delete image setup ${name}? Images already built from it stay in Prism.`)) return;
  try { await api('DELETE', `/api/setups/${encodeURIComponent(name)}`); toast('Deleted.'); await loadStatus(); renderSetups(); }
  catch (e) { toast(e.message, true); }
}

async function sendSetupToGit(name) {
  try { const r = await api('POST', `/api/setups/${encodeURIComponent(name)}/git`); toast(r.message); loadAudit(); }
  catch (e) { toast(e.message, true); }
}

async function pullSetups() {
  if (!confirm('Pull setups from the repository? Setups here with the same name are replaced.')) return;
  try { const r = await api('POST', '/api/setups-pull'); toast(`Pulled ${r.names.join(', ')}.`); await loadStatus(); renderSetups(); }
  catch (e) { toast(e.message, true); }
}

function exportSetups() {
  const names = $$('.setup-pick:checked').map((c) => c.value);
  location.href = `/api/setups-export?names=${encodeURIComponent(names.join(','))}`;
}

async function importSetups(ev) {
  const file = ev.target.files[0];
  ev.target.value = '';
  if (!file) return;
  const bytes = new Uint8Array(await file.arrayBuffer());
  let bin = '';
  for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  try { const r = await api('POST', '/api/setups-import', { zip: btoa(bin) }); toast(`Imported ${r.names.join(', ')}.`); await loadStatus(); renderSetups(); }
  catch (e) { toast(e.message, true); }
}

/* ---------- Settings ---------- */
function checklist(r) {
  if (!r?.results?.length) return r?.detail ? `<p class="hint">${esc(r.detail)}</p>` : '';
  return `<ul class="checklist">${r.results.map((c) => `<li class="${esc(c.status)}"><span class="st">${esc(c.status)}</span><span class="nm">${esc(c.name)}</span><span>${esc(c.detail)}</span></li>`).join('')}</ul>
    ${r.checked ? `<p class="hint">Checked ${esc(fmtWhen(r.checked))}.</p>` : ''}`;
}

function renderSettings() {
  $('#key-protection').textContent = state.status?.keys ?? '';
  $('#pcs').innerHTML = pcs().length ? pcs().map((p) => {
    const where = p.site ? `${esc(p.site.cluster_name)} / ${esc(p.site.subnet_name)}` : `<span class="small">var file ${esc(p.varFile)}${p.varFileOk ? '' : ' <span class="error">missing</span>'}</span>`;
    return `
    <tr>
      <td>${esc(p.name)}</td>
      <td class="mono">${esc(p.endpoint || '')}</td>
      <td>${where}</td>
      <td><button class="linkish" type="button" data-why="${esc(p.id)}" aria-expanded="false">${readyBadge(p.readiness)}</button></td>
      <td class="act">
        <button class="btn small" data-check="${esc(p.id)}">Check again</button>
        <button class="btn small" data-edit="${esc(p.id)}">Edit</button>
        <button class="btn small danger" data-remove="${esc(p.id)}">Remove</button>
      </td>
    </tr>
    <tr class="why" data-why-row="${esc(p.id)}" ${p.readiness?.state === 'notready' ? '' : 'hidden'}><td colspan="5">${checklist(p.readiness)}</td></tr>`;
  }).join('') : '<tr><td colspan="5" class="hint">None yet. Add one below.</td></tr>';
  const repo = state.status?.setupRepo ?? {};
  const rf = $('#repo-form');
  if (document.activeElement?.form !== rf) { rf.url.value = repo.url ?? ''; rf.branch.value = repo.branch ?? 'main'; rf.folder.value = repo.folder ?? ''; }
}

const SITE_FIELDS = ['nutanix_endpoint', 'nutanix_port', 'cluster_name', 'subnet_name'];
function fillSite(site) {
  const f = $('#pc-form');
  for (const k of SITE_FIELDS) f[k].value = site?.[k] ?? (k === 'nutanix_port' ? 9440 : '');
  f.ntp_servers.value = (site?.ntp_servers ?? []).join(', ');
  f.nutanix_insecure.checked = !!site?.nutanix_insecure;
  // Mirrors moved to image setups: say where one found here should go.
  const mirror = site?.repo_mirror_url || site?.mirror;
  const note = $('#pc-mirror-note');
  note.hidden = !mirror;
  note.textContent = mirror ? `This has a package mirror (${mirror}). Mirrors now belong to image setups, since one serves one distro: add it to your setups on the Setups tab.${site?.repo_mirror_url ? ' Builds keep using it until you save this environment.' : ''}` : '';
}
async function importSite(path) {
  const r = await api('POST', '/api/pcs/import', { varFile: path });
  fillSite(r.site);
}

async function editPc(id) {
  const p = pcs().find((x) => x.id === id);
  const f = $('#pc-form');
  f.id.value = p.id; f.name.value = p.name; f.apiKey.value = '';
  f.apiKey.placeholder = 'leave empty to keep the saved key';
  if (p.site) fillSite(p.site);
  else { f.importPath.value = p.varFile; try { await importSite(p.varFile); } catch (e) { toast(e.message, true); } }
  $('#pc-form-title').textContent = `Change ${p.name}`;
  $('#pc-cancel').hidden = false;
  f.scrollIntoView({ behavior: 'smooth', block: 'start' });
}
function resetPcForm() {
  const f = $('#pc-form');
  f.reset(); f.id.value = ''; $('#pc-mirror-note').hidden = true; f.apiKey.placeholder = 'paste the key';
  $('#pc-form-title').textContent = 'Add a Prism Central';
  $('#pc-cancel').hidden = true;
}

function readyToast(name, r) {
  if (r.state === 'ready' || r.state === 'warnings') toast(`${name} is ready to build on.`);
  else toast(`${name} is not ready:\n${(r.results || []).filter((c) => c.status === 'fail').map((c) => `${c.name}: ${c.detail}`).join('\n')}`, true);
}

async function savePc(ev) {
  ev.preventDefault();
  const f = ev.target;
  const site = Object.fromEntries(SITE_FIELDS.map((k) => [k, f[k].value]));
  site.nutanix_port = Number(site.nutanix_port) || 9440;
  site.nutanix_insecure = f.nutanix_insecure.checked;
  site.ntp_servers = f.ntp_servers.value.split(/[\s,]+/).filter(Boolean);
  const body = { name: f.name.value, site, apiKey: f.apiKey.value };
  const btn = $('#pc-save');
  btn.disabled = true; btn.textContent = 'Checking…';
  try {
    const r = f.id.value ? await api('PUT', `/api/pcs/${encodeURIComponent(f.id.value)}`, body) : await api('POST', '/api/pcs', body);
    readyToast(f.name.value, r.readiness);
    resetPcForm();
    if (!state.pc) state.pc = r.id;
    await loadStatus();
    renderSettings();
  } catch (e) { toast(e.message, true); }
  btn.disabled = false; btn.textContent = 'Save and check';
}

async function checkPc(id, btn) {
  const p = pcs().find((x) => x.id === id);
  btn.disabled = true; btn.textContent = 'Checking…';
  try {
    const r = await api('POST', `/api/pcs/${encodeURIComponent(id)}/check`);
    readyToast(p.name, r.readiness);
    await loadStatus();
    renderSettings();
  } catch (e) { toast(e.message, true); btn.disabled = false; btn.textContent = 'Check again'; }
}

async function saveRepo(ev) {
  ev.preventDefault();
  const f = ev.target;
  try {
    await api('PUT', '/api/setup-repo', { url: f.url.value, branch: f.branch.value, folder: f.folder.value });
    toast(f.url.value ? 'Setup repository saved.' : 'Setup repository cleared.');
    await loadStatus();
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
  else if (t.dataset.check) checkPc(t.dataset.check, t);
  else if (t.dataset.why) {
    const row = $(`tr[data-why-row="${CSS.escape(t.dataset.why)}"]`);
    row.hidden = !row.hidden; t.setAttribute('aria-expanded', String(!row.hidden));
  }
  else if (t.dataset.setupEdit) { const x = setupByName(t.dataset.setupEdit); openSetup(x, x.name, `Change ${x.name}`); }
  else if (t.dataset.setupCopy) { const x = setupByName(t.dataset.setupCopy); openSetup({ ...x, name: `${x.name}-copy` }, '', `Copy of ${x.name}`); }
  else if (t.dataset.setupGit) sendSetupToGit(t.dataset.setupGit);
  else if (t.dataset.setupDel) deleteSetup(t.dataset.setupDel);
  else if (t.hasAttribute('data-lv-del')) { t.closest('tr').remove(); setupSummary(); }
  else if (t.dataset.edit) editPc(t.dataset.edit);
  else if (t.dataset.remove) removePc(t.dataset.remove);
});
$('#build-form').addEventListener('submit', startBuild);
$('#pc-form').addEventListener('submit', savePc);
$('#pc-cancel').addEventListener('click', resetPcForm);
$('#pc-import').addEventListener('click', async () => {
  try { await importSite($('#pc-form').importPath.value); toast('Filled in. Check the values, add the name and key, then save.'); }
  catch (e) { toast(e.message, true); }
});
$('#repo-form').addEventListener('submit', saveRepo);
$('#setup-form').addEventListener('submit', saveSetup);
$('#setup-form').addEventListener('input', setupSummary);
$('#setup-distro').addEventListener('change', distroChanged);
$('#setup-cancel').addEventListener('click', () => { $('#setup-form').hidden = true; });
$('#setup-new').addEventListener('click', newSetup);
$('#setup-export').addEventListener('click', exportSetups);
$('#setup-import').addEventListener('change', importSetups);
$('#setup-pull').addEventListener('click', pullSetups);
$('#setup-all').addEventListener('change', (ev) => { $$('.setup-pick').forEach((c) => { c.checked = ev.target.checked; }); });
$('#lv-add').addEventListener('click', () => { $('#lv-rows').insertAdjacentHTML('beforeend', lvRow()); setupSummary(); });
window.addEventListener('hashchange', showTab);
setInterval(loadStatus, 15000);

loadStatus().then(showTab);

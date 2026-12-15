// SPDX-License-Identifier: GPL-3.0-or-later
'use strict';

// The engine owns live state. Edits are a separate draft until Apply succeeds.
const $ = id => document.getElementById(id);
let workspace;
const maxBytes = 4 * 1024 * 1024;
const noTime = '--:--:--:--';
const sources = {cues: 'FFGL cues', file: 'Set file', dashboard: 'Dashboard', empty: 'Empty Set'};
let statusData, live, draft, base, dirty = false, selection;
let online = false, pending = false, stopping = false, refreshing = false, authRequired = false;
let armUnconfirmed = false, goCooldown = false;
let pane = 'cue';
let pairKey = new URLSearchParams(location.hash.slice(1)).get('key');
if (pairKey) history.replaceState(null, '', location.pathname);
try { pairKey ||= sessionStorage.getItem('trigit'); } catch { /* Storage may be disabled. */ }

function node(tag, name, text) {
  const el = document.createElement(tag);
  if (name) el.className = name;
  if (text != null) el.textContent = text;
  return el;
}
function group(name, ...children) {
  const el = node('div', name);
  el.append(...children);
  return el;
}
function put(id, value) {
  const el = $(id);
  if (el.textContent !== value) el.textContent = value;
}
const glyphs = {
  devices:'M5 18H2V4h18v3 M7 22h3m-1-4v4 M13 10h9v12h-9z M17 19h1',
  import:'M12 3v12m-5-5 5 5 5-5 M4 15v6h16v-6',
  export:'M12 15V3m-5 5 5-5 5 5 M4 15v6h16v-6',
  check:'m4 12 5 5L20 6', plus:'M5 12h14M12 5v14', close:'M6 6l12 12M6 18 18 6',
  list:'M4 5h1m4 0h12M4 12h1m4 0h12M4 19h1m4 0h12',
  up:'m6 15 6-6 6 6', down:'m6 9 6 6 6-6',
  go:'M6 4v16l13-8z', stop:'M5 5h14v14H5z',
  edit:'M16 3 4 15l-1 6 6-1 12-12zM13 6l5 5',
  sliders:'M3 5h10m4 0h4M3 12h3m4 0h11M3 19h10m4 0h4M14 3v4M8 10v4m7 3v4',
  bolt:'M14 2 5 13h6l-1 9 9-12h-6z', disarmed:'M13 8l1-6-4 5m-3 3-2 3h6l-1 9 5-6m2-3 2-3h-5M3 3l18 18',
  lock:'M6 10h12v10H6zM8 10V7a4 4 0 0 1 8 0v3', unlock:'M6 10h12v10H6zM8 10V7a4 4 0 0 1 8 0',
  log:'M5 2h10l4 4v16H5zM9 10h6m-6 4h6m-6 4h4',
  radio:'M12 11a1 1 0 1 1 0 2 1 1 0 1 1 0-2m4-3a6 6 0 0 1 0 8m-8 0a6 6 0 0 1 0-8m11-3a10 10 0 0 1 0 14M5 5a10 10 0 0 0 0 14',
  clock:'M12 2a10 10 0 1 1 0 20 10 10 0 1 1 0-20M12 6v6l4 2', back:'m15 4-8 8 8 8',
  remove:'M3 6h18M9 6V3h6v3m-10 0 1 15h12l1-15M10 10v7m4-7v7',
  copy:'M9 9h12v12H9zM15 5V3H3v12h2', target:'M2 12h6m8 0h6M12 2v6m0 8v6M4 12a8 8 0 1 0 16 0 8 8 0 1 0-16 0'
};
function icon(name) {
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
  const path = document.createElementNS(svg.namespaceURI, 'path');
  svg.setAttribute('viewBox','0 0 24 24');
  svg.setAttribute('width','17');
  svg.setAttribute('height','17');
  svg.setAttribute('aria-hidden','true');
  path.setAttribute('fill', ['go','bolt'].includes(name) ? 'currentColor' : 'none');
  path.setAttribute('d', glyphs[name]);
  path.setAttribute('stroke', 'currentColor');
  path.setAttribute('stroke-linecap', 'round');
  path.setAttribute('stroke-linejoin', 'round');
  path.setAttribute('stroke-width', '1.8');
  svg.append(path);
  return svg;
}
document.querySelectorAll('[data-icon]').forEach(el => el.prepend(icon(el.dataset.icon)));
function button(text, onClick, name, symbol, label) {
  const el = node('button', name, text);
  el.type = 'button';
  el.onclick = onClick;
  if (symbol) el.prepend(icon(symbol));
  if (label) {
    el.title = label;
    el.setAttribute('aria-label', label);
  }
  return el;
}
function action(symbol, label, onClick) {
  return button('', onClick, 'quiet small' + (symbol === 'remove' ? ' remove' : ''), symbol, label);
}
const note = text => node('p', 'note', text);
const fill = () => node('span', 'grow');
const line = (...children) => group('line', ...children);
function clearAccess() {
  accessVersion++;
  clearInterval(sharingTimer);
  $('devices').setAttribute('aria-expanded','false');
}
function close() {
  clearAccess();
  $('panel').close();
  $('content').replaceChildren();
}
$('close').onclick = close;
function dialog(title, ...children) {
  clearAccess();
  $('panel').scrollTop = 0;
  put('heading', title);
  $('content').replaceChildren(...children);
  // A non-modal dialog keeps the emergency disarm accessible.
  if (!$('panel').open) $('panel').show();
  $('close').focus();
}
function confirmAction(title, text, label, run, danger = false) {
  const accept = button(label, () => { close(); run(); }, danger ? 'danger' : 'primary');
  dialog(title, note(text), group('actions', button('Cancel', close, 'quiet'), accept));
}
document.addEventListener('keydown', event => {
  if (event.key === 'Escape' && $('panel').open && !authRequired) close();
});
document.addEventListener('pointerdown', event => {
  if ($('panel').open && !$('panel').contains(event.target) && !$('devices').contains(event.target) && !authRequired) close();
});
let toastTimer;
function notify(text, failed = false) {
  put('toast', text);
  $('toast').classList.toggle('failed', failed);
  $('toast').hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { $('toast').hidden = true; }, failed ? 7000 : 2600);
}

async function request(path, data) {
  const headers = {'X-TrigIT':'1'};
  if (pairKey && path !== 'pair') headers.Authorization = 'Bearer ' + pairKey;
  const init = {headers, cache: 'no-store', credentials: 'omit', redirect: 'error'};
  if (data !== undefined) {
    const raw = typeof data === 'string';
    init.method = 'POST';
    init.body = raw ? data : JSON.stringify(data);
    headers['Content-Type'] = raw ? 'text/plain' : 'application/json';
    if (new Blob([init.body]).size > maxBytes) throw Error('This Set exceeds the 4 MiB limit.');
  }
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), data === undefined ? 1800 : 5000);
  try {
    const response = await fetch('/api/' + path, {...init, signal:controller.signal});
    if (path === 'pair' && response.status === 401)
      throw Error('This code is invalid or expired. Ask the host for a new code.');
    if (path === 'pair' && response.status === 429)
      throw Error('Too many attempts. Ask the host for a new code.');
    if (response.status === 401) {
      requireKey();
      throw Error('Pair this device to connect.');
    }
    const value = await response.json();
    if (!response.ok || value.error) throw Error(value.error || 'Request failed (' + response.status + ')');
    return value;
  } finally { clearTimeout(timeout); }
}
let host = 'FFGL', sharingTimer, accessVersion = 0;
const hostName = () => host === 'FFGL' ? 'TrigIT for Resolume' :
  host === 'Standalone' ? 'TrigIT' : 'TrigIT for ' + host;

function requireKey() {
  if (authRequired) return;
  authRequired = true;
  epoch++;
  online = false;
  document.body.classList.add('pairing');
  $('close').hidden = true;
  pairKey = null;
  try { sessionStorage.removeItem('trigit'); } catch { /* Private window. */ }
  const code = tagged('pairCode',node('input'));
  Object.assign(code, {type:'text',inputMode:'numeric',autocomplete:'one-time-code',required:true,pattern:'[0-9]{6}'});
  code.setAttribute('aria-describedby','pairStatus');
  const label = node('label','','Six-digit code');
  label.append(code);
  const form = node('form');
  const feedback = tagged('pairStatus',note(''));
  feedback.setAttribute('role','alert');
  const submit = tagged('pairSubmit',node('button','primary','Connect'));
  submit.disabled = true;
  code.oninput = () => {
    code.value = code.value.replace(/[\s-]/g,'').slice(0,6);
    feedback.textContent = '';
    submit.disabled = !/^\d{6}$/.test(code.value);
  };
  form.append(label,feedback,submit);
  form.onsubmit = async event => {
    event.preventDefault();
    if (submit.disabled) return;
    submit.disabled = true;
    code.readOnly = true;
    submit.textContent = 'Connecting…';
    try {
      const result = await request('pair',code.value);
      if (!result.key) throw Error('Could not connect. Check the code and try again.');
      pairKey = result.key;
      authRequired = false;
      document.body.classList.remove('pairing');
      $('close').hidden = false;
      close();
      schedule(0);
    } catch (e) {
      feedback.textContent = e instanceof TypeError || e.name === 'AbortError' ?
        'The host is unreachable. Check that sharing is on and both devices are on the same network.' : e.message;
      submit.textContent = 'Connect';
      code.readOnly = false;
      code.value = '';
      code.focus();
    }
  };
  dialog('Connect to TrigIT',
    note('Open Devices on the show computer. Enter the code shown there, or scan the QR code with your camera.'),
    form, node('p','address',location.host));
  code.focus();
}

// Use whole pixels per module and preserve the white border on every side.
function joinQR(link) {
  const qr = qrcode(0,'M');
  qr.addData(link);
  qr.make();
  const modules = qr.getModuleCount();
  const step = Math.max(4,Math.floor(230 / (modules + 8)));
  const canvas = tagged('joinQR',node('canvas'));
  canvas.setAttribute('role','img');
  canvas.setAttribute('aria-label','Scan this QR code to connect to TrigIT');
  canvas.width = canvas.height = (modules + 8) * step;
  const ctx = canvas.getContext('2d');
  ctx.fillStyle = '#fff';
  ctx.fillRect(0,0,canvas.width,canvas.height);
  ctx.fillStyle = '#000';
  for (let row=0; row<modules; row++) {
    for (let col=0; col<modules; col++) {
      if (qr.isDark(row,col)) ctx.fillRect((col+4)*step,(row+4)*step,step,step);
    }
  }
  return canvas;
}

function accessStatus(info) {
  host = info.host || 'FFGL';
  document.title = hostName();
  $('devices').classList.toggle('sharing',!!info.enabled || !info.local);
  $('devices').title = !info.local ? 'Connected to ' + hostName() :
    info.enabled ? 'Network access enabled' : 'Connect a phone, tablet or computer';
}
function renderAccess(info,preferred) {
  const children = [];
  if (!info.local) {
    dialog('Connected to ' + hostName(),note('You are controlling ' + location.host + ' on the local network.'),
      button('Disconnect', () => requireKey()));
    return;
  }
  if (!info.enabled) {
    dialog('Devices',
      note('Control ' + hostName() + ' from a phone, tablet or computer on the same private network.'),
      note('Use a trusted network. HTTP is unencrypted and anyone with a pairing link or code can control output.'),
      group('actions',tagged('enableAccess',button('Enable Network Access',() => devices('on'),'primary'))));
    return;
  }
  const urls = info.urls || [];
  const address = urls.includes(preferred) ? preferred : urls[0];
  const links = group('fields');
  const drawLink = url => {
    const link = url + '#key=' + encodeURIComponent(info.key);
    const copy = tagged('copyLink',button('Copy Link',async () => {
      try {
        await navigator.clipboard.writeText(link);
        copy.textContent = 'Copied';
        setTimeout(() => { copy.textContent = 'Copy Link'; },2200);
      } catch {
        const input = node('input');
        input.readOnly = true;
        input.value = link;
        input.setAttribute('aria-label','Pairing link');
        copy.replaceWith(input);
        input.select();
      }
    },'','copy'));
    const base = tagged('joinAddress',node('span','address',url));
    const code = tagged('joinCode',node('strong'));
    code.setAttribute('aria-label','One-time code');
    const expires = tagged('expires',node('span'));
    const renew = tagged('newCode',button('New Code',() => devices('code')));
    links.replaceChildren();
    try { links.append(joinQR(link)); }
    catch { links.append(note('QR code unavailable. Use the link or one-time code below.')); }
    links.append(line(base,copy),group('line codeRow',group('grow',code,expires),renew));
    updateExpiry(info);
  };
  if (address) {
    children.push(note('On the same private network, scan this QR code or open the address below and enter the code.'));
    if (urls.length > 1) children.push(choose('Network adapter',address,urls.map(url=>[url,new URL(url).hostname]),drawLink));
    drawLink(address);
    children.push(links);
  } else {
    children.push(note('No private IPv4 address found. Connect the show computer to Wi-Fi or Ethernet and reopen Devices.'));
  }
  const rotate = tagged('rotateAccess',button('Reset Link…',() => {
    confirmAction('Reset pairing link?', 'This disconnects paired devices and revokes the old link.',
      'Reset Link', () => devices('rotate'),true);
  },'quiet'));
  const disable = tagged('disableAccess',button('Stop Sharing',() => devices('off')));
  children.push(group('actions section joinActions',rotate,disable));
  dialog('Connect a Device', ...children);
  $('devices').setAttribute('aria-expanded','true');
  function updateExpiry(data) {
    const code = links.querySelector('#joinCode');
    if (!code) return;
    const valid = !!data.code && data.expiresIn > 0;
    code.textContent = valid ? data.code : 'Code inactive';
    code.classList.toggle('inactive',!valid);
    links.querySelector('#expires').textContent = valid ?
      'Expires in ' + duration(data.expiresIn) : 'Get a new code to pair.';
  }
  // Detect consumed codes and host-side revocation while this panel is open.
  // Refresh only the code, keeping keyboard focus and the chosen interface.
  const ticket = accessVersion;
  sharingTimer = setInterval(async () => {
    if (ticket !== accessVersion || !$('panel').open || document.hidden) return;
    try {
      const data = await request('access');
      if (ticket !== accessVersion || !$('panel').open) return;
      accessStatus(data);
      if (!data.enabled || data.key !== info.key || String(urls) !== String(data.urls)) {
        renderAccess(data,$('joinAddress')?.textContent);
      } else {
        info = data;
        updateExpiry(data);
      }
    } catch { /* Status polling reports lost connections. */ }
  },2000);
}
async function devices(value) {
  const preferred = $('joinAddress')?.textContent;
  const ticket = ++accessVersion;
  clearInterval(sharingTimer);
  try {
    const info = await request('access',value);
    if (ticket !== accessVersion || authRequired) return;
    accessStatus(info);
    renderAccess(info,preferred);
    $('devices').setAttribute('aria-expanded','true');
  } catch (e) {
    if (ticket === accessVersion) notify(e.message,true);
  }
}
$('devices').onclick = () => $('devices').getAttribute('aria-expanded') === 'true' ? close() : devices();


let timer, polling = false, urgent = false, epoch = 0;
function schedule(delay) {
  clearTimeout(timer);
  timer = setTimeout(poll, delay);
}
async function poll() {
  if (polling) { urgent = true; return; }
  if (authRequired) return;
  polling = true;
  const generation = epoch;
  try {
    const info = await request('status');
    if (generation !== epoch) return;
    if (pairKey && !online) {
      try { sessionStorage.setItem('trigit', pairKey); } catch { /* Optional. */ }
    }
    if (!online) {
      const currentVersion = accessVersion;
      request('access').then(data => {
        if (currentVersion === accessVersion) accessStatus(data);
      }).catch(() => { /* Pairing and connection state are handled by status polling. */ });
    }
    statusData = info;
    if (!pending) armUnconfirmed = false;
    online = true;
    update();
    if (!live || live.revision !== info.revision || refreshing) {
      const current = await request('set');
      if (generation !== epoch || info.revision !== current.revision) { urgent = true; return; }
      normalize(current.document);
      if (live && !dirty && !refreshing && live.revision !== current.revision) selection = undefined;
      live = current;
      refreshing = false;
      if (!dirty) resetDraft();
      else if (workspace === 'show') renderRows();
      offerRecovery();
      update();
    }
  } catch (e) {
    if (generation === epoch) {
      online = false;
      update();
      if (!authRequired) put('message', e.message);
    }
  } finally {
    polling = false;
    if (!authRequired) schedule(urgent ? 0 : !online ? 1200 : document.hidden ? 900 : 125);
    urgent = false;
  }
}
document.addEventListener('visibilitychange', () => schedule(0));
function resetDraft() {
  if (offeredRecovery) backupReset();
  draft = JSON.parse(JSON.stringify(live.document));
  base = live.revision;
  dirty = false;
  if (!selected()) selection = undefined;
  if (!workspace) setWorkspace(draft.set.songs.length ? 'show' : 'edit');
  else { renderRows(); renderEditor(); controls(); }
}
const selected = () => draft?.set.songs.find(cue => cue.id === selection);
const conflict = () => base !== statusData?.revision;
const busy = () => pending || stopping || refreshing;
const editable = () => !!draft && !busy() && !statusData?.options?.locked;
const ready = () => online && !!draft && !conflict() && !busy();
const configurable = () => ready() && !dirty && !statusData.armed;
async function command(payload, message) {
  const emergency = payload.op === 'arm' && !payload.armed;
  const replace = ['apply','restore','options','clearRecordings'].includes(payload.op);
  if (emergency) {
    if (stopping) return;
    stopping = true;
    close();
  } else {
    if (!ready()) return;
    payload.revision = base;
    pending = true;
    if (payload.op === 'arm') armUnconfirmed = true;
  }
  controls();
  try {
    const result = await request('command', payload);
    if (!result.ok) throw Error('The engine rejected this command.');
    if (replace) {
      if (payload.op === 'apply') dirty = false;
      refreshing = true;
    }
    if (message) notify(message);
  } catch (e) {
    notify(e.name === 'AbortError' || e instanceof TypeError ?
      'Command unconfirmed. Verify the engine before trying again.' : e.message, true);
  } finally {
    epoch++;
    if (emergency) stopping = false;
    else pending = false;
    controls();
    schedule(0);
  }
}
$('disarm').onclick = () => command({op:'arm',armed:false});
$('arm').onclick = () => {
  const revision = base;
  const rehearsal = !!statusData.options?.rehearsal;
  confirmAction(rehearsal ? 'Arm rehearsal?' : 'Arm output?',
    rehearsal ? 'Timecode and manual GO will log actions without sending OSC.' :
    'Timecode and manual GO will send OSC to the destinations in “' + draft.set.name + '”.',
    rehearsal ? 'Arm rehearsal' : 'Arm Output', () => {
      if (revision !== base || !ready() || dirty) return notify('Set changed. Review it before arming.', true);
      command({op:'arm',armed:true});
    }, !rehearsal);
};
$('go').onclick = () => {
  if ($('go').disabled) return;
  goCooldown = true;
  setTimeout(() => { goCooldown = false; controls(); }, 320);
  command({op:'go',id:selection});
};
$('go').onkeydown = event => { if (event.repeat) event.preventDefault(); };
$('apply').onclick = () => {
  if (!$('apply').disabled) command({op:'apply',document:draft}, 'Set applied for this session. Export a copy to keep it.');
};
$('discard').onclick = () => confirmAction('Discard edits?', 'Replace this draft with the running Set.', 'Discard', resetDraft, true);
window.addEventListener('beforeunload', event => {
  if (dirty) { event.preventDefault(); event.returnValue = ''; }
});


function uid() { return String(crypto.getRandomValues(new BigUint64Array(1))[0]); }
const isTime = value => typeof value === 'string' && /^(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d:[0-2]\d$/.test(value);
const ipv4 = value => typeof value === 'string' && value.split('.').length === 4 &&
  value.split('.').every(part => /^(?:0|[1-9]\d{0,2})$/.test(part) && +part < 256);
function normalize(document) {
  const valid = value => value && typeof value === 'object' && !Array.isArray(value);
  function requireValid(condition) {
    if (!condition) throw Error('Expected a TrigIT Set v1 with valid songs, destinations and actions.');
  }
  requireValid(document?.format === 'TrigIT Set' && document.version === 1 && valid(document.set));
  const set = document.set;
  function entity(value, ids) {
    requireValid(valid(value));
    value.id ??= uid();
    requireValid(typeof value.id === 'string' && /^(?:0|[1-9]\d{0,19})$/.test(value.id) &&
      BigInt(value.id) <= 18446744073709551615n && !ids.has(value.id));
    ids.add(value.id);
  }
  entity(set, new Set());
  set.name ??= 'Untitled Set';
  set.stopTime ??= 2;
  set.songs ??= [];
  set.destinations ??= [];
  requireValid(typeof set.name === 'string' && typeof set.stopTime === 'number' && Array.isArray(set.songs) && Array.isArray(set.destinations));
  const dests = new Set(), songs = new Set(), actions = new Set();
  for (const dest of set.destinations) {
    entity(dest, dests);
    dest.name ??= '';
    dest.host ??= '';
    dest.port ??= 0;
    requireValid(typeof dest.name === 'string' && typeof dest.host === 'string' && typeof dest.port === 'number' &&
      (dest.usesOSC == null || typeof dest.usesOSC === 'boolean'));
  }
  for (const cue of set.songs) {
    entity(cue, songs);
    cue.name ??= '';
    requireValid(typeof cue.name === 'string' && ((cue.start == null && cue.end == null) ||
      (typeof cue.start === 'string' && typeof cue.end === 'string')));
    for (const key of ['startActions','stopActions']) {
      cue[key] ??= [];
      requireValid(Array.isArray(cue[key]));
      for (const a of cue[key]) {
        entity(a, actions);
        requireValid(typeof a.type === 'string' && typeof a.destination === 'string');
        if (a.type !== 'osc') continue;
        requireValid(valid(a.osc) && typeof a.osc.address === 'string');
        a.osc.arguments ??= [];
        requireValid(Array.isArray(a.osc.arguments));
        for (const arg of a.osc.arguments) {
          requireValid(valid(arg) && Object.keys(arg).length === 1 &&
            (typeof arg.int === 'number' || typeof arg.float === 'number' || typeof arg.string === 'string'));
        }
      }
    }
  }
}
function problem(set) {
  if (!set.name.trim()) return 'Give the Set a name.';
  if (!(set.stopTime >= .5 && set.stopTime <= 30)) return 'Stop time must be 0.5–30 seconds.';
  const destinations = new Set();
  for (const [index,d] of set.destinations.entries()) {
    destinations.add(d.id);
    if (d.usesOSC === false) continue;
    if (!ipv4(d.host) || !Number.isInteger(d.port) || d.port < 1 || d.port > 65535)
      return 'Check the IPv4 address and port for ' + (d.name || 'destination ' + (index + 1)) + '.';
  }
  for (const [index,c] of set.songs.entries()) {
    const prefix = 'Song ' + (index + 1) + '. ';
    if (c.start != null && (!isTime(c.start) || !isTime(c.end) || c.start > c.end))
      return prefix + 'Check start and end (hh:mm:ss:ff).';
    for (const a of [...c.startActions,...c.stopActions]) {
      if (a.type !== 'osc') continue;
      if (!destinations.has(a.destination)) return prefix + 'Choose an OSC destination.';
      if (!/^\/[^\s\0]*$/.test(a.osc.address)) return prefix + 'Use an OSC path starting with /.';
      for (const arg of a.osc.arguments) {
        if (Number.isInteger(arg.int) && arg.int >= -2147483648 && arg.int <= 2147483647) continue;
        if (typeof arg.float === 'number' && Number.isFinite(Math.fround(arg.float))) continue;
        if (typeof arg.string === 'string' && !arg.string.includes('\0')) continue;
        return prefix + 'Check the OSC arguments.';
      }
    }
  }
  return '';
}
function exportSet() {
  const error = problem(draft.set);
  if (error) return notify(error, true);
  const a = node('a');
  a.download = draft.set.name.replace(/[\\/:*?"<>|]/g,'-') + '.trigit';
  a.href = URL.createObjectURL(new Blob([JSON.stringify(draft, null, 2)], {type:'application/json'}));
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 5000);
}
function replaceDraft(doc) {
  if (!editable()) return;
  draft = doc;
  selection = draft.set.songs[0]?.id;
  changed();
  renderRows();
  setWorkspace('edit');
  showPane('cue');
}
function confirmReplace(run) {
  if (dirty) confirmAction('Replace draft?', 'This discards the unapplied edits in this browser.', 'Replace draft', run, true);
  else run();
}
$('import').onclick = () => $('file').click();
$('file').onchange = async () => {
  const file = $('file').files[0];
  $('file').value = '';
  if (!file) return;
  try {
    if (file.size > maxBytes) throw Error('Choose a Set smaller than 4 MiB.');
    const doc = JSON.parse(await file.text());
    normalize(doc);
    confirmReplace(() => replaceDraft(doc));
  } catch (e) { notify(e instanceof SyntaxError ? 'This file is not valid JSON.' : e.message, true); }
};
$('export').onclick = exportSet;

// Keep one tab-local recovery copy. Never arm, apply, or merge it automatically.
let backupTimer, offeredRecovery = false, draftProblem = '';
function backup() {
  clearTimeout(backupTimer);
  try {
    if (!dirty) sessionStorage.removeItem('draft');
    else if (!draftProblem) sessionStorage.setItem('draft', JSON.stringify({draft, base}));
  } catch { /* Export still works when session storage is disabled or full. */ }
}
function backupReset() {
  clearTimeout(backupTimer);
  try { sessionStorage.removeItem('draft'); } catch { /* Optional. */ }
}
window.addEventListener('pagehide', backup);
function offerRecovery() {
  if (offeredRecovery) return;
  offeredRecovery = true;
  try {
    const saved = JSON.parse(sessionStorage.getItem('draft'));
    if (!saved) return;
    normalize(saved.draft);
    dialog('Recover edits?', note('This tab has unapplied edits to “' + saved.draft.set.name + '”. Recovery opens them as a draft.'),
      group('actions', button('Discard', () => { close(); backup(); }), button('Recover draft', () => {
        close();
        base = saved.base;
        replaceDraft(saved.draft);
      }, 'primary')));
  } catch { /* An incomplete backup cannot be opened. */ }
}
function changed() {
  dirty = true;
  draftProblem = problem(draft.set);
  clearTimeout(backupTimer);
  backupTimer = setTimeout(backup, 350);
  controls();
}

const nameOf = cue => cue ? cue.name || 'Untitled Song' : 'No Song';
const columnOf = a => a?.type === 'osc' && /^\/composition\/columns\/([1-9]\d*)\/connect$/.exec(a.osc.address)?.[1];
const sections = {cue:'Songs',set:'Destinations',tools:'Timecode',log:'Fire Log'};
const displayed = () => workspace === 'show' ? live?.document.set : draft?.set;
let rowMap = new Map(), currentID, highlighted, sent = new Set();

function placeImport() {
  if (!rowMap.size && pane === 'cue' && workspace === 'edit') $('songActions').append($('import'));
  else $('files').prepend($('import'));
}
function renderRows() {
  const songs = displayed()?.songs || [];
  const rows = document.createDocumentFragment();
  rowMap = new Map();
  currentID = highlighted = undefined;
  songs.forEach((cue, i) => {
    const row = node('div', 'entry');
    const pick = button('', () => selectCue(cue.id), 'pick');
    pick.append(node('span','symbol'), node('span','name'), node('span','span'));
    pick.onkeydown = event => {
      if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
        event.preventDefault();
        const other = songs[i + (event.key === 'ArrowDown' ? 1 : -1)];
        if (other) { selectCue(other.id, false); rowMap.get(other.id).firstChild.focus(); }
      }
    };
    row.append(pick);
    rowMap.set(cue.id,row);
    rows.append(row);
    paintRow(cue);
  });
  $('rows').replaceChildren(rows);
  document.body.dataset.empty = String(!rowMap.size);
  placeImport();
  put('emptyHint',workspace === 'edit' ? 'Start with a timecode span or open a .trigit file.' : 'Switch to Edit to add Songs.');
  $('rows').hidden = !rowMap.size;
  $('empty').hidden = !!rowMap.size;
  put('nCues', rowMap.size + (rowMap.size === 1 ? ' Song' : ' Songs'));
  put('songCount',String(rowMap.size));
  markRows();
}
function paintRow(cue) {
  const row = rowMap.get(cue.id);
  if (!row) return;
  const [symbol,name,span] = row.firstChild.children;
  name.textContent = nameOf(cue);
  const showing = workspace === 'show';
  const times = cue.start == null ? 'Manual' : showing ? cue.start.replace(/:00$/,'') : cue.start + ' to ' + cue.end;
  span.textContent = times;
  row.firstChild.title = nameOf(cue) + (cue.start ? ', ' + cue.start + ' to ' + cue.end : '');
  const active = cue.id === currentID;
  const fired = !active && sent.has(cue.id) && showing;
  row.classList.toggle('current',active);
  row.classList.toggle('sent',fired);
  const label = active ? 'Current Song' : fired ? 'Sent' : '';
  symbol.replaceChildren();
  if (label) symbol.append(icon(active ? 'go' : 'check'),node('span','sr',label));
}
function markRows() {
  const current = (dirty && workspace === 'edit') || !online ? undefined : statusData?.current;
  if (current !== currentID) {
    const previous = currentID;
    currentID = current;
    for (const cue of displayed().songs) if (cue.id === previous || cue.id === current) paintRow(cue);
    if (workspace === 'show' && !selection) revealSong(currentID);
  }
  if (selection !== highlighted) {
    for (const id of [highlighted,selection]) {
      const row = rowMap.get(id);
      if (!row) continue;
      row.classList.toggle('selected', id === selection);
      row.firstChild.setAttribute('aria-pressed', String(id === selection));
    }
    highlighted = selection;
  }
}
function revealSong(id) {
  const row = rowMap.get(id);
  if (!row || !row.offsetHeight) return;
  const area = $('rows').getBoundingClientRect();
  const bounds = row.getBoundingClientRect();
  if (bounds.top < area.top || bounds.bottom > area.bottom) $('rows').scrollTop += bounds.top - area.top;
}
function selectCue(id, detail = true) {
  selection = id;
  if (workspace === 'edit') {
    if (detail) document.body.dataset.detail = 'true';
    renderEditor();
  }
  controls();
  revealSong(id);
}
function showPane(name, detail = false) {
  pane = name;
  placeImport();
  document.body.dataset.pane = name;
  document.body.dataset.detail = String(detail);
  document.querySelectorAll('nav button').forEach(el => el.setAttribute('aria-pressed', String(el.dataset.pane === name)));
  $('editor').hidden = pane === 'log' || workspace === 'show';
  $('log').hidden = pane !== 'log';
  if (workspace === 'edit') renderEditor();
  controls();
}
function setWorkspace(name) {
  workspace = name;
  document.body.dataset.workspace = name;
  $('show').setAttribute('aria-pressed',String(name === 'show'));
  $('edit').setAttribute('aria-pressed',String(name === 'edit'));
  if (!draft) return;
  if (!displayed().songs.some(cue => cue.id === selection)) selection = undefined;
  renderRows();
  showPane(pane);
  revealSong(selection || currentID);
}
document.querySelectorAll('nav button').forEach(el => el.onclick = () => showPane(el.dataset.pane));
$('show').onclick = () => setWorkspace('show');
$('edit').onclick = () => setWorkspace('edit');
$('back').onclick = () => { showPane('cue'); revealSong(selection); };
$('mode').onclick = () => { setWorkspace('edit'); showPane('tools'); };
$('lock').onclick = () => optionsCommand({locked:!statusData.options.locked});
document.addEventListener('keydown', event => {
  if ((!event.metaKey && !event.ctrlKey) || event.altKey || event.repeat || $('panel').open) return;
  if (['1','2'].includes(event.key)) {
    if (!draft) return;
    event.preventDefault();
    setWorkspace(event.key === '1' ? 'show' : 'edit');
  }
  if (event.shiftKey && event.key.toLowerCase() === 'a') {
    event.preventDefault();
    ($('disarm').hidden ? $('arm') : $('disarm')).click();
  }
});

let historyValue;
function renderLog(events) {
  const value = JSON.stringify(events);
  if (value === historyValue) return;
  historyValue = value;
  const block = document.createDocumentFragment();
  block.append(node('h2','pageTitle','Fire Log'));
  if (!events.length) block.append(note('Triggers and engine messages will appear here.'));
  const labels = {manual:'Manual',sent:'Sent',error:'Failed',info:'Info'};
  for (const event of events) {
    const item = node('div','event');
    const kind = Object.hasOwn(labels,event.kind) ? event.kind : 'info';
    item.append(node('span','kind ' + kind, labels[kind]), node('span','tc',event.timecode || noTime));
    item.append(node('p','',event.message));
    block.append(item);
  }
  $('log').replaceChildren(block);
}
// A stopped or disarmed show begins a new run. Only mark an actual outgoing
// Start Action. Never infer a firing from the playhead or a reused Song name.
function markSent(s) {
  if (!live || !draft) return;
  const fresh = new Set(online && s.armed && s.revision === live.revision ? s.sentIDs || [] : []);
  const old = sent;
  sent = fresh;
  if (workspace !== 'show') return;
  for (const cue of displayed().songs) if (old.has(cue.id) !== fresh.has(cue.id)) paintRow(cue);
}


function controls() {
  const s = statusData || {}, options = s.options || {};
  const safe = ready();
  const armed = !!s.armed;
  const locked = !!options.locked;
  const allowArm = safe && !dirty && !options.recordPort;
  put('armState', online ? (armed ? 'Armed' : 'Disarmed') : (s.revision ? 'Unknown' : 'Connecting'));
  $('armState').classList.toggle('active', armed || !online);
  const canStop = armed || armUnconfirmed || (!online && !!s.revision);
  $('arm').hidden = canStop;
  $('arm').disabled = !allowArm;
  $('arm').title = dirty ? 'Apply or discard edits before arming' : options.recordPort ? 'Stop recording before arming' : 'Arm Output';
  $('disarm').hidden = !canStop;
  $('disarm').disabled = stopping;
  $('devices').disabled = !online;
  $('lock').hidden = !s.options;
  if ($('lock').getAttribute('aria-pressed') !== String(locked) || !$('lock').querySelector('svg')) {
    $('lock').setAttribute('aria-pressed',String(locked));
    $('lock').querySelector('svg')?.remove();
    $('lock').prepend(icon(locked ? 'lock' : 'unlock'));
  }
  $('lock').title = armed ? 'Disarm before changing Show Lock' : locked ? 'Unlock Show' : 'Lock Show';
  $('show').disabled = $('edit').disabled = !draft;
  $('import').disabled = $('add').disabled = !editable();
  $('export').disabled = !draft;
  $('changes').hidden = !dirty;
  if (dirty) {
    put('draftState', conflict() ? 'Set changed elsewhere. Export this draft or discard it.' :
      locked ? 'Show locked. Unlock to apply.' : draftProblem || (armed ? 'Disarm to apply edits.' : 'Unapplied draft'));
    $('apply').disabled = !safe || armed || locked || !!draftProblem;
    $('discard').disabled = busy();
  }
  if (!draft) return;
  markRows();
  const editing = workspace === 'edit';
  put('title',editing ? sections[pane] : displayed().name || 'Untitled Set');
  put('setName',editing ? draft.set.name || 'Untitled Set' : '');
  put('setTitle',draft.set.name || 'Untitled Set');
  put('destCount',String(draft.set.destinations.length));
  put('source',dirty ? 'Local draft' : sources[s.source] || 'TrigIT');
  const cue = displayed().songs.find(c => c.id === selection);
  put('selectedLabel',cue && !cue.startActions.length ? 'No Start Actions' : 'Manual trigger');
  put('selectedName',cue ? nameOf(cue) : 'Select a Song');
  $('go').disabled = !safe || !armed || dirty || goCooldown || !cue?.startActions.length;
  $('go').title = !cue ? 'Select a Song' : dirty ? 'Apply or discard changes first' : !armed ? 'Arm output to trigger' :
    !cue.startActions.length ? 'No Start Actions' : 'Trigger ' + nameOf(cue);
  $('editor').inert = busy();
  for (const button of document.querySelectorAll('.capture')) button.disabled = !online || s.signal !== 'live';
  if ($('editFields')) $('editFields').disabled = !editable();
  if ($('restore')) $('restore').disabled = !configurable() || locked;
  if ($('toolsFields')) $('toolsFields').disabled = !configurable() || locked;
  if ($('lock')) $('lock').disabled = !configurable() || (!locked && !!options.recordPort);
  if ($('capture')) $('capture').disabled = !online || locked || armed || !!options.recordPort || s.signal !== 'live' || !isTime(s.playhead);
  if ($('copyRecords')) $('copyRecords').disabled = !s.recordings?.length || locked || armed || !safe || !!options.recordPort;
  if ($('clear')) $('clear').disabled = !s.recordings?.length || !configurable() || locked || !!options.recordPort;
}
// Compare nominal frame labels, removing the skipped frame numbers for DF.
function frameIndex(time, rate) {
  const [h,m,s,f] = time.split(':').map(Number);
  const minutes = h * 60 + m;
  const skipped = rate === '29.97 DF' ? 2 * (minutes - Math.floor(minutes / 10)) : 0;
  return (minutes * 60 + s) * Math.round(parseFloat(rate)) + f - skipped;
}
function duration(n) {
  const minutes = Math.floor(n / 60);
  const hours = Math.floor(minutes / 60);
  const pad = x => String(x).padStart(2,'0');
  return (hours ? hours + ':' + pad(minutes % 60) : minutes) + ':' + pad(n % 60);
}
function monitor(s) {
  const songs = online && live?.revision === s.revision ? live.document.set.songs : [];
  const current = songs.find(c => c.id === s.current);
  const next = songs.find(c => c.id === s.next);
  put('current',nameOf(current));
  $('current').classList.toggle('idle',!current);
  const rate = s.frameRate;
  const fps = rate === '29.97 DF' ? 30000/1001 : parseFloat(rate);
  const span = !!(current?.start && s.playhead && fps);
  $('progress').hidden = !span;
  if (span) {
    const start = frameIndex(current.start,rate);
    const length = Math.max(1,frameIndex(current.end,rate)-start+1);
    const elapsed = Math.max(0,Math.min(length,frameIndex(s.playhead,rate)-start));
    $('progress').value = elapsed / length;
    put('elapsed',duration(Math.floor(elapsed/fps)) + ' of ' + duration(Math.round(length/fps)));
  } else put('elapsed','');
  $('upcoming').hidden = !next;
  if (next) {
    put('next',nameOf(next));
    const remaining = s.countdown && fps ? Math.ceil(frameIndex(s.countdown,rate) / fps) : null;
    put('countdown',remaining == null ? 'starts at ' + next.start : 'starts in ' + duration(remaining));
    $('upcoming').title = nameOf(next) + ' at ' + next.start;
  }
}
function sourceLine(s) {
  const signal = online ? s.signal : 'offline';
  const source = s.options?.source || 'artnet';
  const redundant = source.endsWith('First');
  const first = source.startsWith('dante') ? 'dante' : 'artnet';
  const second = first === 'artnet' ? 'dante' : 'artnet';
  const names = {artnet:'Art-Net',dante:'Dante LTC'};
  const followingBackup = redundant && s.liveSource === second && signal === 'live';
  const input = names[followingBackup ? second : first];
  const text = {
    live: (followingBackup ? 'Following Backup ' : 'Receiving ') + input, lost:'No signal',
    waiting:'Waiting for ' + input, stopped:'Timecode stopped', unavailable:'Input unavailable', offline:'Disconnected'
  };
  put('signal',text[signal] || 'Connecting');
  $('signal').dataset.state = followingBackup ? 'backup' : signal;
  $('readout').dataset.state = signal;
  const rate = online && s.frameRate ? s.frameRate + ' fps' : '';
  put('rate',signal === 'lost' ? 'Holding the last frame' : rate);
  put('fps',rate);
  put('playhead',online && s.playhead || noTime);
  put('primary',online ? 'Primary ' + names[first] : 'TrigIT');
  const primaryState = !online ? 'Offline' : followingBackup ? (s[first+'Healthy'] ? 'Standby' : 'Lost') :
    ({waiting:'Waiting',lost:'Lost',live:'Live',stopped:'Stopped',unavailable:'Unavailable'})[signal];
  $('connection').dataset.state = primaryState;
  put('primaryState',primaryState || '');
  $('backup').hidden = !redundant || !online;
  if (redundant) {
    put('backupName','Backup ' + names[second]);
    const backupState = followingBackup ? 'Live' : s[second+'Healthy'] ? 'Standby' : 'Idle';
    $('backup').dataset.state = backupState;
    put('backupState',backupState);
  }
  $('notice').hidden = online && signal !== 'unavailable' && signal !== 'lost';
  if (!$('notice').hidden) put('notice',!online ? 'Connection lost. Verify output on the show computer.' :
    signal === 'lost' ? 'Timecode lost. Holding the last frame.' : s.message || 'Timecode input unavailable.');
}
function update() {
  const s = statusData || {}, o = s.options;
  sourceLine(s);
  monitor(s);
  markSent(s);
  put('message',s.message || '');
  $('message').title = s.message || '';
  $('message').dataset.kind = s.history?.[0]?.kind || '';
  renderLog(s.history || []);
  document.querySelector('nav [data-pane=tools]').hidden = !o;
  const flags = [o?.rehearsal && 'Rehearsal', o?.recordPort && 'Recording'].filter(Boolean).join(', ');
  $('mode').hidden = !flags;
  put('mode', flags);
  if (o && pane === 'tools') updateTools(s);
  controls();
}


function field(label, value, change, attrs = {}) {
  const box = node('label','',label);
  const el = node('input');
  Object.assign(el, {type:'text', autocomplete:'off', spellcheck:false, ...attrs});
  const tick = el.type === 'checkbox';
  if (tick) { el.checked = value; box.className = 'tick'; box.prepend(el); }
  else { el.value = value ?? ''; box.append(el); }
  el.oninput = () => change(tick ? el.checked : el.type === 'number' ? el.valueAsNumber : el.value);
  return box;
}
function choose(label, current, options, change) {
  const box = node('label','',label);
  const el = node('select');
  for (const [value,name] of options) el.add(new Option(name, value));
  el.value = current;
  el.onchange = () => change(el.value);
  box.append(el);
  return box;
}
const number = (min, max, step = 1) => ({type:'number', min, max, step, required:true});
function property(label, obj, key, attrs) {
  return field(label, obj[key], value => { obj[key] = value; changed(); if (selected()) paintRow(selected()); }, attrs);
}
function revise(fn) {
  if (!editable()) return;
  const scroll = $('editor').scrollTop;
  fn();
  changed();
  renderRows();
  renderEditor();
  $('editor').scrollTop = scroll;
}
const destination = i => ({id:uid(), name: i ? 'Destination ' + (i + 1) : 'Resolume', host:'127.0.0.1', port:7000, usesOSC:true});
const columnPath = i => '/composition/columns/' + i + '/connect';
function newAction(column) {
  const dests = draft.set.destinations;
  let dest = dests.find(d => d.usesOSC !== false);
  if (!dest) { dest = destination(0); dests.push(dest); }
  return {id:uid(), destination:dest.id, type:'osc', osc:{address:columnPath(column),arguments:[{int:1}]}};
}
function timeAt(f) {
  const n = Math.min(24*3600*30 - 1, Math.max(0, f));
  return [Math.floor(n/108000), Math.floor(n/1800)%60, Math.floor(n/30)%60, n%30].map(v=>String(v).padStart(2,'0')).join(':');
}
function frames(time) {
  const [h,m,s,f] = time.split(':').map(Number);
  return ((h * 60 + m) * 60 + s) * 30 + f;
}
function span() {
  const ends = draft.set.songs.map(c => c.end).filter(isTime);
  const last = ends.reduce((v,t) => t > v ? t : v, '');
  if (last === '23:59:59:29') return {};
  const start = last ? frames(last) + 1 : 108000;
  return {start:timeAt(start),end:timeAt(start + 1799)};
}
function newCue() {
  const n = draft.set.songs.length + 1;
  return {id:uid(),name:'Song ' + n, ...span(),startActions:[newAction(n)],stopActions:[]};
}
function addCue(copy) {
  if (!editable()) return;
  const cue = copy ? JSON.parse(JSON.stringify(copy)) : newCue();
  if (copy) {
    cue.id = uid();
    cue.name += ' copy';
    for (const a of [...cue.startActions,...cue.stopActions]) a.id = uid();
    delete cue.start; delete cue.end;
    Object.assign(cue,span());
  }
  draft.set.songs.push(cue);
  selection = cue.id;
  changed();
  renderRows();
  songTab = 'timing';
  showPane('cue',true);
  $('rows').scrollTop = $('rows').scrollHeight;
  $('editor').querySelector('input')?.select();
}
$('add').onclick = () => addCue();
function moves(list, item, label) {
  const index = list.indexOf(item);
  const move = step => revise(() => {
    list.splice(index,1);
    list.splice(index + step,0,item);
  });
  const up = action('up','Move ' + label + ' up',() => move(-1));
  const down = action('down','Move ' + label + ' down',() => move(1));
  up.disabled = index === 0;
  down.disabled = index === list.length-1;
  return [up,down];
}
function oscEditor(a, list) {
  const block = node('div','block');
  const top = line(node('h3','',a.type === 'osc' ? 'OSC' : a.type),fill());
  if (list.length > 1) top.append(...moves(list,a,'action'));
  top.append(action('remove','Remove action',() => revise(() => list.splice(list.indexOf(a),1))));
  block.append(top);
  if (a.type !== 'osc') {
    block.append(note('Preserved on export. This engine sends OSC only.'));
    return block;
  }
  const dests = draft.set.destinations.map(d => [d.id,(d.name || d.host) + (d.usesOSC === false ? ' (off)' : '')]);
  block.append(choose('Destination',a.destination,dests,id => { a.destination = id; changed(); }));
  if (!dests.length) block.append(button('Edit destinations', () => showPane('set')));
  const path = property('OSC address',a.osc,'address',{className:'tc',required:true,pattern:'/\\S*'});
  const column = columnOf(a);
  const shortcut = action('target','Use a Resolume column', () => revise(() => { a.osc.address = columnPath(1); }));
  block.append(column ? line(field('Resolume column',column,v => {
    a.osc.address = columnPath(v);
    path.lastChild.value = a.osc.address;
    changed();
    paintRow(selected());
  },number(1,2147483647)), button('Custom path', () => path.lastChild.select(), 'quiet')) : line(path, shortcut));
  if (column) {
    path.lastChild.onchange = () => renderEditor();
    block.append(path);
  }
  const args = a.osc.arguments;
  for (const [i,arg] of args.entries()) {
    const type = Object.keys(arg)[0];
    const kind = choose('Type',type,[['int','Integer'],['float','Float'],['string','String']],key => revise(() => {
      args[i] = {[key]:key === 'string' ? String(arg[type]) : +arg[type] || 0};
    }));
    const val = property('Argument ' + (i+1),arg,type,type === 'int' ? number(-2147483648,2147483647) :
      type === 'float' ? number(-3.402823466e38,3.402823466e38,'any') : {});
    block.append(line(kind,val,action('remove','Remove argument ' + (i+1),() => revise(() => args.splice(i,1)))));
  }
  block.append(button('Add Argument', () => revise(() => args.push({int:1})), 'quiet', 'plus'));
  return block;
}
function timeField(label, cue, key) {
  const box = property(label,cue,key,{className:'tc',placeholder:'hh:mm:ss:ff',maxLength:11});
  const input = box.lastChild;
  input.onchange = () => {
    let v = input.value.trim().replace(/[;.]/g,':');
    if (/^\d{8}$/.test(v)) v = v.match(/../g).join(':');
    if (isTime(v)) { input.value = cue[key] = v; changed(); paintRow(cue); }
    input.setAttribute('aria-invalid', String(!isTime(v)));
  };
  return box;
}
let songTab = 'timing';
function cueEditor(el, cue) {
  const list = draft.set.songs;
  const id = cue.id;
  const index = list.indexOf(cue);
  const remove = () => confirmAction('Delete Song?', 'Remove “' + nameOf(cue) + '” and all its Actions from this draft.', 'Delete Song', () => {
    if (list !== draft.set.songs || list[index]?.id !== id) return;
    revise(() => { list.splice(index,1); selection = (list[index] || list[index-1])?.id; });
    if (!selection) showPane('cue');
  }, true);
  const title = tagged('detailTitle',node('h2','pageTitle',nameOf(cue)));
  const tabs = group('segmented');
  tabs.setAttribute('role','group');
  tabs.setAttribute('aria-label','Song settings');
  for (const [tab,text] of [['timing','Timing'],['actions','Actions']]) {
    const trigger = tagged(tab + 'Tab',button(text,() => {
      songTab = tab;
      renderEditor();
      $(tab + 'Tab').focus();
    }));
    trigger.setAttribute('aria-pressed',String(tab === songTab));
    tabs.append(trigger);
  }
  $('editor').prepend(group('fields detailHead',title,tabs));
  if (songTab === 'actions') {
    for (const [key,label] of [['startActions','Start'],['stopActions','Stop']]) {
      const actions = cue[key];
      const head = group('line',node('h3','',label + ' Actions'),fill(),button('Add OSC',() => revise(() => {
        actions.push(newAction(index + 1));
      }), '', 'plus', 'Add ' + label + ' OSC action'));
      el.append(head);
      if (!actions.length) el.append(note('No ' + label + ' Actions'));
      for (const a of actions) el.append(oscEditor(a,actions));
    }
    return;
  }
  const name = property('Song name',cue,'name');
  name.addEventListener('input',() => put('detailTitle',nameOf(cue)));
  el.append(name);
  const timing = group('block',field('Use timecode',cue.start != null,enable => revise(() => {
    if (enable) Object.assign(cue, {start:'00:00:00:00',end:'00:00:59:29'}, span());
    else { delete cue.start; delete cue.end; }
  }),{type:'checkbox'}));
  if (cue.start != null) {
    for (const [key,label] of [['start','Start'],['end','End']]) {
      const capture = button('Capture',() => {
        if (online && statusData.signal === 'live' && isTime(statusData.playhead))
          revise(() => { cue[key] = statusData.playhead; });
      },'capture');
      capture.setAttribute('aria-label','Capture ' + label);
      timing.append(group('line timeField',timeField(label,cue,key),capture));
    }
  } else timing.append(note('Use manual GO to trigger this Song.'));
  el.append(node('h3','','Timecode span'),timing);
  const overlap = note('The timecode overlaps another Song. The first matching Song takes priority.');
  overlap.classList.add('warn');
  const detect = () => {
    overlap.hidden = !cue.start || !list.some(c => c !== cue && c.start && cue.start <= c.end && c.start <= cue.end);
  };
  el.oninput = detect;
  detect();
  el.append(overlap,group('line section',...moves(list,cue,'Song'),fill(),
    button('Duplicate',() => addCue(cue)), action('remove','Delete Song',remove)));
}


function setEditor(el) {
  const set = draft.set;
  const create = () => confirmReplace(() => replaceDraft({format:'TrigIT Set',version:1,
    set:{id:uid(),name:'New Set',stopTime:2,destinations:[destination(0)],songs:[]}}));
  el.append(line(node('h2','pageTitle','Set settings'), fill(), button('New Set',create,'','plus')),
    property('Set name',set,'name'), property('Stop time (seconds)',set,'stopTime',number(.5,30,'any')),
    note('After this gap, resuming timecode inside a Song can trigger it again.'),
    group('line section',node('h3','','Destinations'),fill(),button('Add',() => revise(() => {
      set.destinations.push(destination(set.destinations.length));
    }),'','plus','Add destination')));
  const referenced = new Set(set.songs.flatMap(s=>[...s.startActions,...s.stopActions]).map(a=>a.destination));
  for (const [i,d] of set.destinations.entries()) {
    const remove = action('remove','Remove destination',() => revise(() => set.destinations.splice(i,1)));
    if (referenced.has(d.id)) { remove.disabled = true; remove.title = 'Reassign linked actions to remove this destination'; }
    const card = group('block', line(field('OSC enabled',d.usesOSC !== false,v => revise(() => { d.usesOSC = v; }), {type:'checkbox'}),remove),
      property('Destination name',d,'name'), line(property('IPv4 address',d,'host'),property('Port',d,'port',number(1,65535))));
    el.append(card);
  }
  el.append(note('Apply replaces the running Set for this session. Export a .trigit file to keep these edits.'));
  if (statusData.source === 'dashboard') {
    const revision = base;
    const restoreName = host === 'FFGL' ? 'Restore FFGL Set' : 'Restore Original Set';
    const restore = button(restoreName,() => confirmAction(restoreName + '?', 'This removes the dashboard Set from the engine. Export a copy first to keep it.',
      'Restore', () => {
        if (revision === base && configurable()) command({op:'restore'}, 'Original Set restored.');
      }, true));
    restore.id = 'restore';
    el.append(restore);
  }
  el.append(group('fields section', node('h3','',hostName()), note('Originally created by Jonathan Rikner'), note('GPL-3.0-or-later')));
}
function renderEditor() {
  const el = $('editor');
  el.replaceChildren();
  el.scrollTop = 0;
  if (!draft || el.hidden) return;
  if (pane === 'tools') {
    if (statusData.options) toolsEditor(el);
  } else if (pane === 'cue' && !selected()) {
    el.append(group('empty',node('strong','','Select a Song'),note('Choose a Song to edit its timing and OSC Actions.')));
  } else {
    const fields = node('fieldset','fields');
    fields.id = 'editFields';
    fields.disabled = !editable();
    el.append(fields);
    if (pane === 'cue') cueEditor(fields,selected());
    else setEditor(fields);
  }
  controls();
}


function tagged(id, el) { el.id = id; return el; }
function optionsCommand(options) {
  if (configurable()) command({op:'options',options},'Session settings updated.');
}
function addCaptures(events) {
  if (!editable() || statusData.armed || !events?.length) return;
  const byTime = new Map();
  for (const {timecode,column} of events) {
    if (!isTime(timecode) || !Number.isInteger(column) || column < 1) return notify('Invalid column or timecode.', true);
    if (!byTime.has(timecode)) byTime.set(timecode,[]);
    byTime.get(timecode).push(column);
  }
  const times = Array.from(byTime.keys()).sort();
  const added = times.map((start, i) => {
    const columns = byTime.get(start);
    const end = timeAt(times[i+1] ? frames(times[i+1])-1 : frames(start)+29);
    return {id:uid(), name:'Column ' + columns.join(' + '), start, end, startActions:columns.map(newAction),stopActions:[]};
  });
  const overlap = added.some(c=>draft.set.songs.some(x=>x.start && x.start <= c.end && c.start <= x.end));
  draft.set.songs.push(...added);
  selection = added[0].id;
  changed();
  renderRows();
  songTab = 'timing';
  showPane('cue',true);
  $('rows').scrollTop = $('rows').scrollHeight;
  notify(overlap ? 'Captured times overlap existing Songs. Review the spans before applying.' : 'Added to draft. Check destinations and times.', overlap);
}
function toolsEditor(el) {
  const o = statusData.options;
  const fields = tagged('toolsFields',node('fieldset','fields'));
  el.append(group('fields', node('h2','pageTitle','Timecode'),
    tagged('settingsHint',note('')),fields));
  const options = {...o};
  const source = choose('Timecode input',o.source,[['artnet','Art-Net'],['dante','Dante LTC'],['artnetFirst','Art-Net + Dante backup'],
    ['danteFirst','Dante + Art-Net backup']],value => { options.source = value; dante.hidden = value === 'artnet'; });
  const dante = group('block',note('Match an existing Dante multicast flow. Use 0.0.0.0 for the default interface.'),
    line(field('Group',o.group,v => options.group = v),field('Local IPv4',o.interface,v => options.interface = v)),
    line(field('Flow channels',o.channels,v => options.channels = v,number(1,64)),field('LTC channel',o.channel,v => options.channel = v,number(1,64))),
    line(choose('Bits',o.bits,[16,24,32].map(n=>[n,n]),v => options.bits = +v),
      choose('Sample rate (Hz)',o.sampleRate,[44100,48000,88200,96000,176400,192000].map(n=>[n,n]),v => options.sampleRate = +v)));
  dante.hidden = o.source === 'artnet';
  const save = button('Save Settings', () => {
    if (!Number.isInteger(options.offset) || options.offset < -300 || options.offset > 300)
      return notify('Set an offset from −300 to +300 frames.',true);
    if (options.source !== 'artnet' && (!ipv4(options.group) || !options.group.startsWith('239.255.') || !ipv4(options.interface) ||
       !Number.isInteger(options.channels) || !Number.isInteger(options.channel) || options.channel > options.channels))
      return notify('Check the Dante group, local IP and channel settings.',true);
    optionsCommand(options);
  },'primary');
  fields.append(field('Rehearsal (log only, no OSC)',o.rehearsal,v => options.rehearsal = v,{type:'checkbox'}),
    source,dante,field('Offset (frames)',o.offset,v => options.offset = v,number(-300,300)),
    note('Positive offsets advance the playhead. Negative offsets delay it.'),save);
  const recPort = field('OSC feedback port',o.recordPort || 17038,() => {},number(1024,65535));
  recPort.lastChild.disabled = !!o.recordPort;
  const record = button(o.recordPort ? 'Stop Recording' : 'Record Columns',() => {
    if (!o.recordPort && !recPort.lastChild.reportValidity()) return;
    optionsCommand({recordPort:o.recordPort ? 0 : recPort.lastChild.valueAsNumber});
  },o.recordPort ? 'danger' : '');
  const column = field('Column',1,() => {},number(1,2147483647));
  const capture = tagged('capture',button('Capture at Playhead',() => {
    if (column.lastChild.reportValidity()) addCaptures([{timecode:statusData.playhead,column:column.lastChild.valueAsNumber}]);
  },'', 'target'));
  const copy = tagged('copyRecords',button('Copy to Draft',() => addCaptures(statusData.recordings)));
  const clear = tagged('clear',button('Clear',() => {
    const revision = base;
    confirmAction('Clear recordings?', 'The recorded triggers will be removed from this session.', 'Clear', () => {
      if (configurable() && base === revision) command({op:'clearRecordings'},'Recordings cleared.');
    },true);
  },'quiet remove'));
  el.firstChild.append(group('fields section', node('h3','','Column capture'),
    note('Send Resolume column connect messages to 127.0.0.1 on this port. Record with live timecode and output disarmed.'),
    tagged('recordFields',group('line',recPort,record)),tagged('take',note('')),line(copy,clear),line(column,capture)),
    group('fields section',node('h3','','Signal & local ports'),tagged('health',note('')),tagged('ports',note(''))));
  updateTools(statusData);
}
function updateTools(s) {
  if (!$('health')) return;
  const o = s.options;
  put('settingsHint',s.armed ? 'Disarm to change settings.' : dirty ? 'Apply or discard your draft before changing settings.' :
    o.locked ? 'Editing is locked. Disarm remains available.' : 'Settings apply to this session.');
  const records = s.recordings || [];
  const last = records[records.length-1];
  put('take', records.length + ' captured' + (last ? '. Last column ' + last.column + ' at ' + last.timecode : ''));
  put('health',['Art-Net ' + (s.artnetHealthy ? 'live' : 'idle'),'Dante ' + (s.danteHealthy ? 'live' : 'idle')].join(', '));
  put('ports',(s.diagnostics || []).join('\n') || 'Reading local listeners…');
  $('recordFields').lastChild.disabled = !configurable() || o.locked;
  $('capture').disabled = !!o.recordPort || s.signal !== 'live' || o.locked || s.armed;
}

if (!pairKey && !['127.0.0.1','localhost','[::1]'].includes(location.hostname)) requireKey();
else poll();

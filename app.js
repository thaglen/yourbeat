import { db } from './db.js';

const VERSION = '0.1.2';
const IS_IOS = /iPhone|iPad|iPod/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
const SR = 44100;
// Model order is drums, bass, other, vocals, guitar, piano. UI shows them in this order:
const STEMS = [
  { i: 3, name: 'Vocals', color: '#ff6b9a' },
  { i: 4, name: 'Guitar', color: '#ff9f43' },
  { i: 1, name: 'Bass', color: '#54a0ff' },
  { i: 0, name: 'Drums', color: '#feca57' },
  { i: 5, name: 'Piano', color: '#a29bfe' },
  { i: 2, name: 'Other', color: '#1dd1a1' },
];
const app = document.getElementById('app');
const $ = (sel, root = app) => root.querySelector(sel);
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);
const fmt = (sec) => {
  sec = Math.max(0, sec);
  const m = Math.floor(sec / 60), s = Math.floor(sec % 60), t = Math.floor((sec * 10) % 10);
  return `${m}:${String(s).padStart(2, '0')}.${t}`;
};
const uid = () => Date.now().toString(36) + Math.random().toString(36).slice(2, 7);

function toast(msg, ms = 2600) {
  const t = document.getElementById('toast');
  t.textContent = msg;
  t.classList.add('show');
  clearTimeout(toast.h);
  toast.h = setTimeout(() => t.classList.remove('show'), ms);
}

// ---------- audio engine ----------
let ctx, node, nodeReady;
async function engine() {
  if (!ctx) {
    try { if (navigator.audioSession) navigator.audioSession.type = 'playback'; } catch {}
    try { ctx = new AudioContext({ sampleRate: SR, latencyHint: 'playback' }); }
    catch { ctx = new AudioContext({ latencyHint: 'playback' }); }
    nodeReady = ctx.audioWorklet.addModule('player.worklet.js?v=' + VERSION).then(() => {
      node = new AudioWorkletNode(ctx, 'yourbeat-player', { numberOfInputs: 0, outputChannelCount: [2] });
      node.connect(ctx.destination);
      node.port.onmessage = (e) => onEngineMsg(e.data);
    });
  }
  if (ctx.state !== 'running') ctx.resume().catch(() => {});
  await nodeReady;
  return node;
}
const send = (m, t) => node && node.port.postMessage(m, t || []);

// ---------- state ----------
let view = { name: 'library' };
let cur = null;           // { song, pos, playing }
let worker = null;
let wakeLock = null;

function defaultState() {
  return { vol: [1, 1, 1, 1, 1, 1], mute: [0, 0, 0, 0, 0, 0], solo: [0, 0, 0, 0, 0, 0], tempo: 1, semis: 0,
    loopA: null, loopB: null, loopOn: false, metroOn: false, countIn: 0, metroVol: 0.6 };
}

function gains(st) {
  const anySolo = st.solo.some(Boolean);
  return st.vol.map((v, i) => (anySolo ? (st.solo[i] ? v : 0) : (st.mute[i] ? 0 : v)));
}

let saveTimer;
function saveSoon() {
  clearTimeout(saveTimer);
  saveTimer = setTimeout(() => cur && db.putSong(cur.song), 400);
}

// ---------- library ----------
async function showLibrary() {
  if (cur?.playing) send({ type: 'pause' });
  cur = null;
  view = { name: 'library' };
  const songs = (await db.songs()).sort((a, b) => b.createdAt - a.createdAt);
  app.innerHTML = `
    <h1>Your<span>Beat</span></h1>
    <p class="muted">Split a song into vocals, guitar, bass, drums, piano and other. Then mute your part and play along, or isolate it to learn it.</p>
    <div class="row" style="margin:14px 0">
      <button class="primary" id="imp">＋ Import song</button>
      <button id="rec">🎙 Listen and record</button>
      <button id="impPack">Import stem pack</button>
      <input type="file" id="file" accept="audio/*,.mp3,.m4a,.aac,.wav,.aif,.aiff,.flac,.caf" class="hidden">
      <input type="file" id="packFile" class="hidden">
    </div>
    <div class="card hidden" id="recBox">
      <h2>Listen and record</h2>
      <p class="small muted">Play the song out loud on another device, such as a speaker or your PC, and hold this phone near it. Quality is lower than an imported file, but fine for learning parts. A quiet room helps.</p>
      <canvas id="recMeter" style="width:100%;height:18px;border-radius:6px;background:var(--panel2);display:block"></canvas>
      <div class="row" style="margin-top:10px">
        <button class="primary" id="recStart">● Start recording</button>
        <button class="hidden" id="recStop">■ Stop and save</button>
        <span id="recTime" class="muted" style="font-variant-numeric:tabular-nums"></span>
        <span class="spacer"></span>
        <button class="ghost" id="recClose">Close</button>
      </div>
    </div>
    ${crashNotice()}
    <ul class="songlist">
      ${songs.length ? songs.map((s) => `
        <li data-id="${s.id}">
          <div style="flex:1;min-width:0">
            <div class="name">${esc(s.name)}</div>
            <div class="muted small">${fmt(s.length / SR).slice(0, -2)}${s.bpm ? ` · ${s.bpm} BPM` : ''}</div>
          </div>
          <span class="badge ${s.separated ? 'ok' : ''}">${s.separated ? '6 stems' : 'not split'}</span>
        </li>`).join('') : '<p class="muted">No songs yet. Import an MP3, M4A or WAV file to start.</p>'}
    </ul>
    <div class="card">
      <h2>Getting songs in</h2>
      <ul class="help small">
        <li><b>Apple Music streaming songs can't be imported.</b> They are copy-protected, so no app can record them.</li>
        <li><b>Songs bought on the iTunes Store work.</b> On your PC, open the Apple Music app, download the purchase, and copy the .m4a file to iCloud Drive. Then tap Import song here and pick it in Files.</li>
        <li><b>Listen and record</b> captures a song playing out loud on another device through the mic. It's lower quality, but works for anything you can play on a speaker.</li>
        <li>Any MP3, M4A, WAV or AIFF you own works too, from CDs, Bandcamp, Amazon and similar.</li>
        <li><b>Faster splitting:</b> open this page in Chrome on your PC, split the song there, tap <i>Export stem pack</i>, save it to iCloud Drive, and use <i>Import stem pack</i> on your phone.</li>
      </ul>
    </div>
    <div class="card">
      <h2>Settings</h2>
      <div class="row"><label for="be">Separation engine</label>
        <select id="be">
          <option value="auto">Automatic${IS_IOS ? ' (processor on iPhone and iPad)' : ''}</option>
          <option value="webgpu">Graphics chip (WebGPU, faster)</option>
          <option value="wasm">Processor (slower, uses less memory)</option>
        </select></div>
      <p class="muted small" id="modelInfo">Checking downloaded models…</p>
      <div class="row"><button id="delModels" class="ghost danger">Delete downloaded models</button></div>
      <p class="muted small">Version ${VERSION}. Songs and stems are stored only on this device.</p>
    </div>`;
  $('#imp').onclick = () => { engine(); $('#file').click(); };
  $('#impPack').onclick = () => $('#packFile').click();
  $('#rec').onclick = () => { $('#recBox').classList.remove('hidden'); };
  $('#recClose').onclick = () => { stopRecording(false); $('#recBox').classList.add('hidden'); };
  $('#recStart').onclick = startRecording;
  $('#recStop').onclick = () => stopRecording(true);
  $('#file').onchange = (e) => e.target.files[0] && importAudio(e.target.files[0]);
  $('#packFile').onchange = (e) => e.target.files[0] && importPack(e.target.files[0]);
  app.querySelectorAll('.songlist li').forEach((li) => (li.onclick = () => openSong(li.dataset.id)));
  const be = $('#be');
  be.value = localStorage.getItem('yb.backend') || 'auto';
  be.onchange = () => localStorage.setItem('yb.backend', be.value);
  const w = getWorker();
  w.postMessage({ type: 'modelStatus' });
  $('#delModels').onclick = () => w.postMessage({ type: 'deleteModels' });
}

function crashNotice() {
  const raw = localStorage.getItem('yb.splitting');
  if (!raw) return '';
  localStorage.removeItem('yb.splitting');
  let name = 'the song';
  try { name = '“' + JSON.parse(raw).name + '”'; } catch {}
  return `<div class="card" style="border-color:var(--danger)">
    <h2 style="color:var(--danger)">The last split didn't finish</h2>
    <p class="small">Splitting ${esc(name)} stopped, most likely because the ${IS_IOS ? 'phone' : 'browser'} ran out of memory.
    Close other apps and try again. If it keeps happening, split the song on a computer, tap <i>Export stem pack</i>, and use <i>Import stem pack</i> here.</p>
  </div>`;
}

function peaksOf(i16, n, buckets = 800) {
  const out = new Array(buckets).fill(0);
  const per = Math.max(1, Math.floor(n / buckets));
  for (let b = 0; b < buckets; b++) {
    let m = 0;
    const end = Math.min(n, (b + 1) * per);
    for (let i = b * per; i < end; i += 4) {
      const v = Math.abs(i16[2 * i]) + Math.abs(i16[2 * i + 1]);
      if (v > m) m = v;
    }
    out[b] = Math.min(1, m / 65536);
  }
  return out;
}

async function importAudio(file) {
  toast('Reading ' + file.name + '…', 10000);
  try {
    await engine();
    const buf = await file.arrayBuffer();
    let ab = await ctx.decodeAudioData(buf);
    if (ab.sampleRate !== SR) {
      const off = new OfflineAudioContext(2, Math.ceil(ab.duration * SR), SR);
      const src = off.createBufferSource();
      src.buffer = ab; src.connect(off.destination); src.start();
      ab = await off.startRendering();
    }
    const n = ab.length;
    const L = ab.getChannelData(0), R = ab.numberOfChannels > 1 ? ab.getChannelData(1) : L;
    const i16 = new Int16Array(n * 2);
    for (let i = 0; i < n; i++) {
      i16[2 * i] = Math.max(-1, Math.min(1, L[i])) * 32767;
      i16[2 * i + 1] = Math.max(-1, Math.min(1, R[i])) * 32767;
    }
    const song = {
      id: uid(), name: file.name.replace(/\.[^.]+$/, ''), createdAt: Date.now(), length: n,
      peaks: peaksOf(i16, n), separated: false, bpm: null, beatOffset: 0, beatsPerBar: 4,
      markers: [], mixes: [], state: defaultState(),
    };
    await db.putAudio(song.id + ':orig', i16);
    await db.putSong(song);
    navigator.storage?.persist?.();
    toast('Imported');
    openSong(song.id);
  } catch (err) {
    console.error(err);
    toast("Couldn't read that file: " + (err.message || err), 6000);
  }
}

// ---------- listen and record (microphone) ----------
let rec = null;
async function startRecording() {
  try {
    await engine();
    const stream = await navigator.mediaDevices.getUserMedia({ audio: {
      echoCancellation: false, noiseSuppression: false, autoGainControl: false, channelCount: 2 } });
    const types = ['audio/mp4', 'audio/webm;codecs=opus', 'audio/webm', ''];
    const mimeType = types.find((t) => !t || MediaRecorder.isTypeSupported(t));
    const mr = new MediaRecorder(stream, mimeType ? { mimeType, audioBitsPerSecond: 256000 } : undefined);
    const chunks = [];
    mr.ondataavailable = (e) => e.data.size && chunks.push(e.data);
    const an = ctx.createAnalyser(); an.fftSize = 1024;
    const srcNode = ctx.createMediaStreamSource(stream); srcNode.connect(an);
    rec = { stream, mr, chunks, an, srcNode, t0: Date.now(), save: false };
    mr.onstop = async () => {
      stream.getTracks().forEach((t) => t.stop());
      srcNode.disconnect();
      const r = rec; rec = null;
      if (!r.save || !chunks.length) return;
      const type = mr.mimeType || chunks[0].type || 'audio/mp4';
      const ext = type.includes('webm') ? 'webm' : 'm4a';
      const name = prompt('Name this recording', 'Recording ' + new Date().toLocaleString()) || 'Recording';
      importAudio(new File(chunks, name + '.' + ext, { type }));
    };
    mr.start(1000);
    $('#recStart').classList.add('hidden');
    $('#recStop').classList.remove('hidden');
    recTick();
  } catch (err) {
    toast("Couldn't use the microphone: " + (err.message || err), 6000);
  }
}
function recTick() {
  if (!rec) return;
  const cv = document.getElementById('recMeter');
  const tEl = document.getElementById('recTime');
  if (cv) {
    const d = new Float32Array(rec.an.fftSize); rec.an.getFloatTimeDomainData(d);
    let pk = 0; for (const v of d) pk = Math.max(pk, Math.abs(v));
    const dpr = devicePixelRatio || 1; cv.width = cv.clientWidth * dpr; cv.height = cv.clientHeight * dpr;
    const g = cv.getContext('2d');
    g.fillStyle = pk > 0.95 ? '#ef5b5b' : '#4cc38a';
    g.fillRect(0, 0, cv.width * Math.min(1, pk), cv.height);
  }
  if (tEl) tEl.textContent = fmt((Date.now() - rec.t0) / 1000);
  requestAnimationFrame(recTick);
}
function stopRecording(save) {
  if (!rec) return;
  rec.save = save;
  rec.mr.stop();
  const a = document.getElementById('recStart'), b = document.getElementById('recStop');
  a && a.classList.remove('hidden'); b && b.classList.add('hidden');
}

// Stems are stored either whole (array of 6 Int16Array) or in pieces written during the split.
async function loadStems(id, length) {
  const v = await db.getAudio(id + ':stems');
  if (!v) return null;
  if (Array.isArray(v)) return v;
  const stems = Array.from({ length: 6 }, () => new Int16Array(length * 2));
  for (let c = 0; c < v.chunks; c++) {
    const piece = await db.getAudio(`${id}:stemchunk:${c}`);
    if (!piece) throw new Error('Missing part of the stems. Try Split again.');
    for (let k = 0; k < 6; k++) stems[k].set(piece.stems[k], piece.off * 2);
  }
  return stems;
}

// ---------- stem pack (export/import) ----------
const MAGIC = 'YBEAT1\0\0';
async function exportPack() {
  const s = cur.song;
  const stems = await loadStems(s.id, s.length);
  if (!stems) return toast('Split the song first');
  const header = { v: 1, name: s.name, sr: SR, length: s.length, bpm: s.bpm, beatOffset: s.beatOffset,
    beatsPerBar: s.beatsPerBar, markers: s.markers, mixes: s.mixes, peaks: s.peaks, order: 'drums,bass,other,vocals,guitar,piano' };
  let json = new TextEncoder().encode(JSON.stringify(header));
  const pad = (8 + 4 + json.length) % 2;
  const len = new Uint8Array(4); new DataView(len.buffer).setUint32(0, json.length, true);
  const blob = new Blob([MAGIC, len, json, new Uint8Array(pad), ...stems], { type: 'application/octet-stream' });
  const fname = s.name.replace(/[\\/:*?"<>|]/g, '_') + '.yourbeat';
  const f = new File([blob], fname, { type: 'application/octet-stream' });
  if (navigator.canShare?.({ files: [f] })) {
    try { await navigator.share({ files: [f], title: s.name }); return; } catch (e) { if (e.name === 'AbortError') return; }
  }
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob); a.download = fname; a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 60000);
}

async function importPack(file) {
  try {
    toast('Reading stem pack…', 10000);
    const head = new Uint8Array(await file.slice(0, 12).arrayBuffer());
    if (new TextDecoder().decode(head.slice(0, 6)) !== 'YBEAT1') throw new Error('Not a YourBeat stem pack');
    const jl = new DataView(head.buffer).getUint32(8, true);
    const h = JSON.parse(new TextDecoder().decode(await file.slice(12, 12 + jl).arrayBuffer()));
    let p = 12 + jl + ((12 + jl) % 2);
    const bytes = h.length * 4;
    const stems = [];
    for (let k = 0; k < 6; k++, p += bytes) stems.push(new Int16Array(await file.slice(p, p + bytes).arrayBuffer()));
    const orig = new Int16Array(h.length * 2);
    for (let i = 0; i < orig.length; i++) {
      let v = 0; for (let k = 0; k < 6; k++) v += stems[k][i];
      orig[i] = v > 32767 ? 32767 : v < -32768 ? -32768 : v;
    }
    const song = { id: uid(), name: h.name, createdAt: Date.now(), length: h.length, peaks: h.peaks || peaksOf(orig, h.length),
      separated: true, bpm: h.bpm, beatOffset: h.beatOffset || 0, beatsPerBar: h.beatsPerBar || 4,
      markers: h.markers || [], mixes: h.mixes || [], state: defaultState() };
    await db.putAudio(song.id + ':orig', orig);
    await db.putAudio(song.id + ':stems', stems);
    await db.putSong(song);
    toast('Stem pack imported');
    openSong(song.id);
  } catch (err) {
    toast("Couldn't import: " + (err.message || err), 6000);
  }
}

// ---------- separation ----------
function getWorker() {
  if (!worker) {
    worker = new Worker('separator.worker.js?v=' + VERSION, { type: 'module' });
    worker.onmessage = (e) => onWorkerMsg(e.data);
    worker.onerror = (e) => { toast('Separation worker error: ' + (e.message || 'unknown'), 6000); setSplitUI(false); };
  }
  return worker;
}

async function startSplit() {
  const s = cur.song;
  const orig = await db.getAudio(s.id + ':orig');
  cur.splitting = true;
  setSplitUI(true, 0, 'Getting ready…');
  try { wakeLock = await navigator.wakeLock?.request('screen'); } catch {}
  localStorage.setItem('yb.splitting', JSON.stringify({ id: s.id, name: s.name, at: Date.now() }));
  getWorker().postMessage({ type: 'separate', songId: s.id, audio: orig.buffer, length: s.length,
    backend: localStorage.getItem('yb.backend') || 'auto', lowMemory: IS_IOS || localStorage.getItem('yb.lowmem') === '1' }, [orig.buffer]);
}

function releaseWake() { try { wakeLock?.release(); } catch {} wakeLock = null; }

async function onWorkerMsg(m) {
  if (m.type === 'modelStatus') {
    const el = document.getElementById('modelInfo');
    if (el) el.textContent = m.cached.length
      ? 'Downloaded models: ' + m.cached.map((k) => (k === 'webgpu' ? 'graphics-chip model (285 MB)' : 'processor model (136 MB)')).join(', ')
      : 'No separation model downloaded yet. It downloads the first time you split a song.';
    return;
  }
  if (m.type === 'log') { console.log('[separator]', m.message); return; }
  if (m.type === 'backend') { console.log('[separator] backend', m.backend, 'threads', m.threads); return; }
  if (m.type === 'progress') { setSplitUI(true, m.value, m.text); return; }
  if (m.type === 'error') {
    releaseWake();
    localStorage.removeItem('yb.splitting');
    if (cur) cur.splitting = false;
    setSplitUI(false);
    toast(m.message === 'Cancelled' ? 'Split cancelled' : 'Split failed: ' + m.message, 8000);
    return;
  }
  if (m.type === 'done') {
    releaseWake();
    localStorage.removeItem('yb.splitting');
    // free the model's memory before loading the stems
    worker.terminate(); worker = null;
    const song = cur && cur.splitting ? cur.song : null;
    if (!song) return;
    await db.putAudio(song.id + ':stems', { chunked: true, chunks: m.chunks });
    song.separated = true;
    if (m.beat && !song.bpm) { song.bpm = m.beat.bpm; song.beatOffset = m.beat.offset; }
    await db.putSong(song);
    cur.splitting = false;
    toast(`Split into 6 stems in ${Math.round(m.seconds)} s`);
    openSong(song.id, cur.pos);
  }
}

function setSplitUI(busy, value, text) {
  const box = document.getElementById('splitBox');
  if (!box) return;
  $('#splitBtn').classList.toggle('hidden', busy);
  $('#splitCancel').classList.toggle('hidden', !busy);
  $('#splitProg').classList.toggle('hidden', !busy);
  if (busy) {
    $('#splitProg > div').style.width = Math.round((value || 0) * 100) + '%';
    $('#splitText').textContent = text || '';
  } else {
    $('#splitText').textContent = 'Separation runs on this device. The first time, it downloads a model of about 136 to 285 MB. Keep this screen open while it works.';
  }
}

// ---------- song view ----------
async function openSong(id, startPos = 0) {
  const song = await db.getSong(id);
  if (!song) return showLibrary();
  song.state = Object.assign(defaultState(), song.state || {});
  const prevSplitting = cur?.splitting && cur.song.id === id;
  cur = { song, pos: startPos, playing: false, splitting: prevSplitting, taps: [] };
  view = { name: 'song', id };
  renderSong();
  await engine();
  const orig = await db.getAudio(id + ':orig');
  let stems = null;
  if (song.separated) {
    try { stems = await loadStems(id, song.length); } catch (err) { toast(err.message, 6000); }
  }
  const tracks = stems ? stems.map((a) => a.buffer) : [orig.buffer];
  send({ type: 'load', tracks, length: song.length, pos: startPos, gains: stems ? gains(song.state) : [1] }, tracks);
  pushSettings();
}

function pushSettings() {
  const s = cur.song, st = s.state;
  send({ type: 'tempo', value: st.tempo });
  send({ type: 'pitch', semis: st.semis });
  send({ type: 'loop', on: st.loopOn && st.loopA != null && st.loopB != null, a: st.loopA, b: st.loopB });
  send({ type: 'metro', metro: { on: st.metroOn, bpm: s.bpm || 0, offset: s.beatOffset || 0, bpb: s.beatsPerBar || 4, vol: st.metroVol } });
  if (s.separated) send({ type: 'gains', gains: gains(st) });
}

function renderSong() {
  const s = cur.song, st = s.state;
  app.innerHTML = `
    <div class="top">
      <button class="ghost" id="back" aria-label="Back to library">‹ Songs</button>
      <div class="title">${esc(s.name)}</div>
    </div>
    <canvas class="wave" id="wave"></canvas>
    <div class="times"><span id="tPos">0:00.0</span><span id="tLoop"></span><span>${fmt(s.length / SR)}</span></div>
    <div class="transport">
      <button id="toStart" aria-label="Back to start or loop start">⏮</button>
      <button id="back5" aria-label="Back 5 seconds">−5</button>
      <button class="primary play" id="play" aria-label="Play">▶</button>
      <button id="fwd5" aria-label="Forward 5 seconds">+5</button>
      <button id="cin" class="${st.countIn ? 'on' : ''}" aria-label="Count-in">${st.countIn ? st.countIn + ' ♩' : 'Count'}</button>
    </div>

    <div class="card ${s.separated ? 'hidden' : ''}" id="splitBox">
      <h2>Split into stems</h2>
      <p class="small muted" id="splitText"></p>
      <div class="progress hidden" id="splitProg"><div></div></div>
      <div class="row">
        <button class="primary" id="splitBtn">Split into 6 stems</button>
        <button class="hidden" id="splitCancel">Cancel</button>
      </div>
    </div>

    <div class="grid">
      <div class="card ${s.separated ? '' : 'hidden'}">
        <h2>Mixer</h2>
        ${STEMS.map((x) => `
          <div class="ch" data-i="${x.i}">
            <span class="dot" style="background:${x.color}"></span>
            <span class="lbl">${x.name}</span>
            <button class="m" aria-label="Mute ${x.name}">M</button>
            <button class="s" aria-label="Solo ${x.name}">S</button>
            <input type="range" min="0" max="100" step="1" aria-label="${x.name} volume">
            <span class="val"></span>
          </div>`).join('')}
        <div class="row tight" style="margin-top:8px">
          <select id="playAlong" aria-label="Play along">
            <option value="">Play along: mute…</option>
            ${STEMS.map((x) => `<option value="${x.i}">Mute ${x.name.toLowerCase()}</option>`).join('')}
          </select>
          <select id="isolate" aria-label="Isolate">
            <option value="">Isolate: hear only…</option>
            ${STEMS.map((x) => `<option value="${x.i}">Only ${x.name.toLowerCase()}</option>`).join('')}
          </select>
          <button id="mixReset">Reset</button>
        </div>
      </div>

      <div class="card">
        <h2>Speed and key</h2>
        <div class="slider-row">
          <span>Speed</span><button id="spdDn">−</button>
          <input type="range" id="spd" min="25" max="150" step="5" aria-label="Speed">
          <button id="spdUp">＋</button><span class="v" id="spdV"></span>
        </div>
        <div class="slider-row">
          <span>Key</span><button id="keyDn">−</button>
          <input type="range" id="key" min="-12" max="12" step="1" aria-label="Key shift in semitones">
          <button id="keyUp">＋</button><span class="v" id="keyV"></span>
        </div>
        <p class="muted small">Speed keeps the pitch. Key shifts by semitones, for example −1 for a half-step-down tuning.</p>
        <div class="row"><button id="skReset">Reset speed and key</button></div>
      </div>

      <div class="card">
        <h2>Loop and markers</h2>
        <div class="row tight">
          <button id="setA">Set A</button>
          <button id="setB">Set B</button>
          <button id="loopOn" class="${st.loopOn ? 'on' : ''}">Loop ${st.loopOn ? 'on' : 'off'}</button>
          <button id="loopClear" class="ghost">Clear</button>
        </div>
        <div class="row tight" style="margin-top:8px">
          <button id="addMarker">＋ Marker here</button>
        </div>
        <ul class="markers" id="markers"></ul>
      </div>

      <div class="card">
        <h2>Metronome and count-in</h2>
        <div class="row tight">
          <button id="metroOn" class="${st.metroOn ? 'on' : ''}">Click ${st.metroOn ? 'on' : 'off'}</button>
          <input type="number" id="bpm" min="30" max="300" step="0.1" value="${s.bpm || ''}" placeholder="BPM" aria-label="Song tempo in BPM">
          <span class="muted small">BPM</span>
          <button id="tap">Tap</button>
        </div>
        <div class="row tight" style="margin-top:8px">
          <button id="beat1">Beat 1 is now</button>
          <select id="bpb" aria-label="Beats per bar">
            ${[2, 3, 4, 5, 6, 7, 12].map((n) => `<option value="${n}" ${n === (s.beatsPerBar || 4) ? 'selected' : ''}>${n} beats / bar</option>`).join('')}
          </select>
          <select id="countSel" aria-label="Count-in length">
            ${[[0, 'No count-in'], [2, 'Count-in 2'], [4, 'Count-in 4'], [8, 'Count-in 8']].map(([v, l]) => `<option value="${v}" ${v === st.countIn ? 'selected' : ''}>${l}</option>`).join('')}
          </select>
        </div>
        <div class="slider-row"><span>Click vol</span><span></span><input type="range" id="mvol" min="0" max="100" value="${Math.round(st.metroVol * 100)}"><span></span><span></span></div>
        <p class="muted small">${s.bpm ? 'The tempo was estimated from the drums. ' : ''}Tap along to set the tempo, and press “Beat 1 is now” on a downbeat while playing to line up the click.</p>
      </div>

      <div class="card ${s.separated ? '' : 'hidden'}">
        <h2>Saved mixes</h2>
        <div class="row tight">
          <input type="text" id="mixName" placeholder="Name, e.g. Drums out, 80%" style="flex:1;min-width:160px">
          <button id="mixSave">Save</button>
        </div>
        <ul class="markers" id="mixes"></ul>
      </div>

      <div class="card">
        <h2>Song</h2>
        <div class="row tight">
          <button id="rename">Rename</button>
          <button id="export" class="${s.separated ? '' : 'hidden'}">Export stem pack</button>
          <button id="resplit" class="${s.separated ? '' : 'hidden'} ghost">Split again</button>
          <span class="spacer"></span>
          <button id="del" class="ghost danger">Delete</button>
        </div>
      </div>
    </div>`;
  bindSong();
  setSplitUI(!!cur.splitting, 0, cur.splitting ? 'Working…' : '');
  refreshMixer(); refreshSK(); refreshMarkers(); refreshMixes(); drawWave();
}

function bindSong() {
  const s = cur.song, st = s.state;
  $('#back').onclick = showLibrary;
  $('#play').onclick = togglePlay;
  $('#toStart').onclick = () => seek(st.loopOn && st.loopA != null ? st.loopA : 0);
  $('#back5').onclick = () => seek(cur.pos - 5 * SR);
  $('#fwd5').onclick = () => seek(cur.pos + 5 * SR);
  $('#cin').onclick = () => { st.countIn = st.countIn ? 0 : 4; $('#countSel').value = st.countIn; refreshCin(); saveSoon(); };
  $('#splitBtn').onclick = startSplit;
  $('#splitCancel').onclick = () => worker?.postMessage({ type: 'cancel' });

  // mixer
  app.querySelectorAll('.ch').forEach((row) => {
    const i = +row.dataset.i;
    $('.m', row).onclick = () => { st.mute[i] = st.mute[i] ? 0 : 1; mixChanged(); };
    $('.s', row).onclick = () => { st.solo[i] = st.solo[i] ? 0 : 1; mixChanged(); };
    const r = $('input', row);
    r.oninput = () => { st.vol[i] = r.value / 100; mixChanged(); };
    $('.lbl', row).ondblclick = () => { st.vol[i] = 1; mixChanged(); };
  });
  $('#playAlong').onchange = (e) => {
    if (e.target.value === '') return;
    const i = +e.target.value; st.solo.fill(0); st.mute.fill(0); st.mute[i] = 1; e.target.value = ''; mixChanged();
  };
  $('#isolate').onchange = (e) => {
    if (e.target.value === '') return;
    const i = +e.target.value; st.solo.fill(0); st.mute.fill(0); st.solo[i] = 1; e.target.value = ''; mixChanged();
  };
  $('#mixReset').onclick = () => { st.vol.fill(1); st.mute.fill(0); st.solo.fill(0); mixChanged(); };

  // speed & key
  const spd = $('#spd'), key = $('#key');
  spd.oninput = () => setTempo(spd.value / 100);
  key.oninput = () => setSemis(+key.value);
  $('#spdDn').onclick = () => setTempo(st.tempo - 0.05);
  $('#spdUp').onclick = () => setTempo(st.tempo + 0.05);
  $('#keyDn').onclick = () => setSemis(st.semis - 1);
  $('#keyUp').onclick = () => setSemis(st.semis + 1);
  $('#skReset').onclick = () => { setTempo(1); setSemis(0); };

  // loop & markers
  $('#setA').onclick = () => { st.loopA = Math.round(cur.pos); if (st.loopB != null && st.loopB <= st.loopA) st.loopB = null; loopChanged(); };
  $('#setB').onclick = () => {
    const p = Math.round(cur.pos);
    if (st.loopA == null || p <= st.loopA) return toast('Set A first, then B later in the song');
    st.loopB = p; st.loopOn = true; loopChanged();
  };
  $('#loopOn').onclick = () => {
    if (st.loopA == null || st.loopB == null) return toast('Set A and B first');
    st.loopOn = !st.loopOn; loopChanged();
  };
  $('#loopClear').onclick = () => { st.loopA = st.loopB = null; st.loopOn = false; loopChanged(); };
  $('#addMarker').onclick = () => {
    const label = prompt('Marker name (Verse, Chorus, Solo…)', 'Marker ' + (s.markers.length + 1));
    if (label == null) return;
    s.markers.push({ t: Math.round(cur.pos), label });
    s.markers.sort((a, b) => a.t - b.t);
    refreshMarkers(); drawWave(); saveSoon();
  };

  // metronome
  $('#metroOn').onclick = () => {
    if (!s.bpm) return toast('Set the BPM first (type it or tap along)');
    st.metroOn = !st.metroOn;
    $('#metroOn').classList.toggle('on', st.metroOn);
    $('#metroOn').textContent = 'Click ' + (st.metroOn ? 'on' : 'off');
    metroChanged();
  };
  $('#bpm').onchange = (e) => { const v = parseFloat(e.target.value); s.bpm = v >= 30 && v <= 300 ? v : null; metroChanged(); };
  $('#tap').onclick = () => {
    const now = performance.now();
    cur.taps = cur.taps.filter((t) => now - t < 3000);
    cur.taps.push(now);
    if (cur.taps.length >= 3) {
      const iv = (cur.taps[cur.taps.length - 1] - cur.taps[0]) / (cur.taps.length - 1);
      const songBpm = (60000 / iv) * (cur.playing ? 1 / st.tempo : 1);
      s.bpm = Math.round(songBpm * 10) / 10;
      $('#bpm').value = s.bpm;
      metroChanged();
    }
  };
  $('#beat1').onclick = () => {
    if (!s.bpm) return toast('Set the BPM first');
    s.beatOffset = Math.round(cur.pos);
    metroChanged(); toast('Beat 1 set');
  };
  $('#bpb').onchange = (e) => { s.beatsPerBar = +e.target.value; metroChanged(); };
  $('#countSel').onchange = (e) => { st.countIn = +e.target.value; refreshCin(); saveSoon(); };
  $('#mvol').oninput = (e) => { st.metroVol = e.target.value / 100; metroChanged(); };

  // mixes
  $('#mixSave').onclick = () => {
    const name = $('#mixName').value.trim() || `Mix ${s.mixes.length + 1}`;
    s.mixes.push({ name, vol: [...st.vol], mute: [...st.mute], solo: [...st.solo], tempo: st.tempo, semis: st.semis });
    $('#mixName').value = '';
    refreshMixes(); saveSoon(); toast('Mix saved');
  };

  // song
  $('#rename').onclick = () => {
    const n = prompt('Song name', s.name);
    if (n && n.trim()) { s.name = n.trim(); $('.top .title').textContent = s.name; saveSoon(); }
  };
  $('#export').onclick = exportPack;
  $('#resplit').onclick = () => {
    if (!confirm('Split this song again? The current stems are replaced when it finishes.')) return;
    $('#splitBox').classList.remove('hidden');
    startSplit();
  };
  $('#del').onclick = async () => {
    if (!confirm(`Delete “${s.name}” and its stems from this device?`)) return;
    send({ type: 'pause' });
    await db.deleteSong(s.id);
    showLibrary();
  };

  // waveform seek
  const cv = $('#wave');
  const seekFromEvent = (e) => {
    const r = cv.getBoundingClientRect();
    const x = Math.min(1, Math.max(0, (e.clientX - r.left) / r.width));
    seek(x * s.length);
  };
  cv.onpointerdown = (e) => { cv.setPointerCapture(e.pointerId); seekFromEvent(e); cv.onpointermove = seekFromEvent; };
  cv.onpointerup = cv.onpointercancel = () => { cv.onpointermove = null; };
}

function refreshCin() {
  const st = cur.song.state, b = $('#cin');
  b.classList.toggle('on', !!st.countIn);
  b.textContent = st.countIn ? st.countIn + ' ♩' : 'Count';
}

function mixChanged() {
  refreshMixer();
  send({ type: 'gains', gains: gains(cur.song.state) });
  saveSoon();
}

function refreshMixer() {
  const st = cur.song.state, g = gains(st);
  app.querySelectorAll('.ch').forEach((row) => {
    const i = +row.dataset.i;
    $('.m', row).classList.toggle('on', !!st.mute[i]);
    $('.s', row).classList.toggle('on', !!st.solo[i]);
    $('input', row).value = Math.round(st.vol[i] * 100);
    $('.val', row).textContent = Math.round(st.vol[i] * 100) + '%';
    row.classList.toggle('off', g[i] === 0);
  });
}

function setTempo(v) {
  const st = cur.song.state;
  st.tempo = Math.round(Math.min(1.5, Math.max(0.25, v)) * 100) / 100;
  send({ type: 'tempo', value: st.tempo });
  refreshSK(); saveSoon();
}
function setSemis(v) {
  const st = cur.song.state;
  st.semis = Math.min(12, Math.max(-12, Math.round(v)));
  send({ type: 'pitch', semis: st.semis });
  refreshSK(); saveSoon();
}
function refreshSK() {
  const st = cur.song.state;
  $('#spd').value = Math.round(st.tempo * 100);
  $('#spdV').textContent = Math.round(st.tempo * 100) + '%';
  $('#key').value = st.semis;
  $('#keyV').textContent = (st.semis > 0 ? '+' : '') + st.semis;
}

function loopChanged() {
  const st = cur.song.state;
  $('#loopOn').classList.toggle('on', st.loopOn);
  $('#loopOn').textContent = 'Loop ' + (st.loopOn ? 'on' : 'off');
  send({ type: 'loop', on: st.loopOn && st.loopA != null && st.loopB != null, a: st.loopA, b: st.loopB });
  if (st.loopOn && st.loopA != null && (cur.pos < st.loopA || cur.pos > st.loopB)) seek(st.loopA);
  drawWave(); saveSoon();
}

function metroChanged() {
  const s = cur.song, st = s.state;
  send({ type: 'metro', metro: { on: st.metroOn && !!s.bpm, bpm: s.bpm || 0, offset: s.beatOffset || 0, bpb: s.beatsPerBar || 4, vol: st.metroVol } });
  saveSoon();
}

function refreshMarkers() {
  const s = cur.song, ul = $('#markers');
  ul.innerHTML = s.markers.map((m, k) => `
    <li><span class="t">${fmt(m.t / SR).slice(0, -2)}</span><span class="lab">${esc(m.label)}</span>
      <button data-go="${k}">Go</button><button data-a="${k}" title="Loop from this marker to the next">Loop</button><button data-del="${k}" class="ghost danger" aria-label="Delete marker">✕</button></li>`).join('');
  ul.querySelectorAll('[data-go]').forEach((b) => (b.onclick = () => seek(s.markers[+b.dataset.go].t)));
  ul.querySelectorAll('[data-a]').forEach((b) => (b.onclick = () => {
    const k = +b.dataset.a, st = s.state;
    st.loopA = s.markers[k].t;
    st.loopB = k + 1 < s.markers.length ? s.markers[k + 1].t : s.length;
    st.loopOn = true; loopChanged(); seek(st.loopA);
  }));
  ul.querySelectorAll('[data-del]').forEach((b) => (b.onclick = () => { s.markers.splice(+b.dataset.del, 1); refreshMarkers(); drawWave(); saveSoon(); }));
}

function refreshMixes() {
  const s = cur.song, ul = $('#mixes');
  ul.innerHTML = s.mixes.length ? s.mixes.map((m, k) => `
    <li><span class="lab">${esc(m.name)}</span><button data-use="${k}">Use</button><button data-del="${k}" class="ghost danger" aria-label="Delete mix">✕</button></li>`).join('')
    : '<li class="muted small" style="border:0">No saved mixes yet.</li>';
  ul.querySelectorAll('[data-use]').forEach((b) => (b.onclick = () => {
    const m = s.mixes[+b.dataset.use], st = s.state;
    st.vol = [...m.vol]; st.mute = [...m.mute]; st.solo = [...m.solo];
    mixChanged(); setTempo(m.tempo ?? 1); setSemis(m.semis ?? 0);
    toast('Using “' + m.name + '”');
  }));
  ul.querySelectorAll('[data-del]').forEach((b) => (b.onclick = () => { s.mixes.splice(+b.dataset.del, 1); refreshMixes(); saveSoon(); }));
}

async function togglePlay() {
  await engine();
  if (cur.playing) { send({ type: 'pause' }); cur.playing = false; }
  else { send({ type: 'play', countIn: cur.song.state.countIn || 0 }); cur.playing = true; }
  updatePlayBtn();
}
function updatePlayBtn() { const b = $('#play'); if (b) { b.textContent = cur.playing ? '❚❚' : '▶'; b.setAttribute('aria-label', cur.playing ? 'Pause' : 'Play'); } }

function seek(pos) {
  if (!cur) return;
  cur.pos = Math.max(0, Math.min(cur.song.length, pos));
  send({ type: 'seek', pos: cur.pos });
  drawWave();
}

function onEngineMsg(m) {
  if (!cur) return;
  if (m.type === 'pos') {
    cur.pos = m.pos;
    if (cur.playing !== m.playing) { cur.playing = m.playing; updatePlayBtn(); }
    if (!drawWave.pending) { drawWave.pending = true; requestAnimationFrame(() => { drawWave.pending = false; drawWave(); }); }
  } else if (m.type === 'ended') { cur.playing = false; updatePlayBtn(); }
}

function drawWave() {
  if (!cur || view.name !== 'song') return;
  const cv = document.getElementById('wave');
  if (!cv) return;
  const s = cur.song, st = s.state;
  const dpr = window.devicePixelRatio || 1;
  const w = cv.clientWidth, h = cv.clientHeight;
  if (cv.width !== Math.round(w * dpr) || cv.height !== Math.round(h * dpr)) { cv.width = Math.round(w * dpr); cv.height = Math.round(h * dpr); }
  const g = cv.getContext('2d');
  g.setTransform(dpr, 0, 0, dpr, 0, 0);
  g.clearRect(0, 0, w, h);
  const X = (p) => (p / s.length) * w;
  if (st.loopA != null) {
    const a = X(st.loopA), b = st.loopB != null ? X(st.loopB) : a + 2;
    g.fillStyle = st.loopOn ? 'rgba(255,122,69,.22)' : 'rgba(255,255,255,.08)';
    g.fillRect(a, 0, Math.max(2, b - a), h);
  }
  const pk = s.peaks, n = pk.length, px = X(cur.pos);
  for (let i = 0; i < n; i++) {
    const x = (i / n) * w, bh = Math.max(1, pk[i] * (h - 10));
    g.fillStyle = x < px ? '#ff7a45' : '#4a5562';
    g.fillRect(x, (h - bh) / 2, Math.max(1, w / n - 0.5), bh);
  }
  g.fillStyle = '#ffd27a';
  for (const m of s.markers) g.fillRect(X(m.t), 0, 2, 12);
  g.fillStyle = '#fff';
  g.fillRect(px - 1, 0, 2, h);
  const tp = document.getElementById('tPos');
  if (tp) tp.textContent = fmt(cur.pos / SR);
  const tl = document.getElementById('tLoop');
  if (tl) tl.textContent = st.loopA != null ? `A ${fmt(st.loopA / SR).slice(0, -2)}${st.loopB != null ? ' – B ' + fmt(st.loopB / SR).slice(0, -2) : ''}` : '';
}

window.addEventListener('resize', () => drawWave());
document.addEventListener('keydown', (e) => {
  if (view.name !== 'song' || e.target.matches('input,select,textarea')) return;
  if (e.code === 'Space') { e.preventDefault(); togglePlay(); }
});

// ---------- service worker ----------
if ('serviceWorker' in navigator && location.protocol === 'https:' || location.hostname === 'localhost') {
  navigator.serviceWorker?.register('sw.js').then((reg) => {
    // reload once so cross-origin isolation (multi-threaded CPU separation) takes effect
    if (!self.crossOriginIsolated && !sessionStorage.getItem('yb.coi') && reg.active) {
      sessionStorage.setItem('yb.coi', '1');
      location.reload();
    }
  }).catch(() => {});
  navigator.serviceWorker?.addEventListener('controllerchange', () => {
    if (!self.crossOriginIsolated && !sessionStorage.getItem('yb.coi')) { sessionStorage.setItem('yb.coi', '1'); location.reload(); }
  });
}

window.__yb = { db, get cur() { return cur; }, openSong, importAudio };
showLibrary();

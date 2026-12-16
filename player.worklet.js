// YourBeat playback engine (AudioWorklet).
// Mixes up to 6 int16 stereo tracks with per-track gains, then applies
// WSOLA time-stretching and pitch shifting, A-B looping, a metronome and count-in.

const SRC_RATE = 44100;
const G = 2048;          // grain length (source-domain samples)
const H = 512;           // synthesis hop (75% overlap)
const NORM = 0.5;        // periodic Hann at 75% overlap sums to 2
const SEARCH = 300;      // WSOLA search range (samples either side)
const K = 96;            // correlation points
const KSTEP = 3;         // spacing between correlation points
const WIN = new Float32Array(G);
for (let i = 0; i < G; i++) WIN[i] = (0.5 - 0.5 * Math.cos((2 * Math.PI * i) / G)) * NORM;

class YourBeatPlayer extends AudioWorkletProcessor {
  constructor() {
    super();
    this.tracks = [];
    this.len = 0;
    this.gTarget = new Float32Array(0);
    this.gCur = new Float32Array(0);
    this.gStart = new Float32Array(0);
    this.gStep = new Float32Array(0);
    this.playing = false;
    this.tempo = 1;
    this.pitch = 1;
    this.rs = SRC_RATE / sampleRate; // source samples per output sample at 1x
    this.ana = 0;            // analysis (source) position of the next grain
    this.lastStart = 0;      // source position of the newest grain
    this.grains = [];
    this.since = H;
    this.jumped = true;
    this.loop = { on: false, a: 0, b: 0 };
    this.metro = { on: false, bpm: 0, offset: 0, bpb: 4, vol: 0.6 };
    this.lastBeat = null;
    this.countIn = 0;        // output samples of count-in left
    this.countBeatLen = 0;
    this.countBeatsTotal = 0;
    this.click = { left: 0, freq: 1000, phase: 0, amp: 0 };
    this.blocks = 0;
    this.mixL = 0; this.mixR = 0;
    this.ref = new Float32Array(K);
    this.buf = new Float32Array(2 * SEARCH + Math.ceil(K * KSTEP * 2.2) + 8);
    this.port.onmessage = (e) => this.onMsg(e.data);
  }

  onMsg(m) {
    switch (m.type) {
      case 'load': {
        this.tracks = m.tracks.map((b) => new Int16Array(b));
        this.len = m.length;
        const n = this.tracks.length;
        this.gTarget = new Float32Array(n).fill(1);
        if (m.gains) this.gTarget.set(m.gains.slice(0, n));
        this.gCur = Float32Array.from(this.gTarget);
        this.gStart = new Float32Array(n);
        this.gStep = new Float32Array(n);
        this.grains = [];
        this.ana = Math.min(m.pos || 0, this.len);
        this.jumped = true;
        this.playing = false;
        break;
      }
      case 'gains':
        for (let i = 0; i < this.gTarget.length; i++) this.gTarget[i] = m.gains[i] ?? 0;
        break;
      case 'play':
        if (this.ana >= this.len - 1) this.ana = this.loop.on ? this.loop.a : 0;
        this.jumped = true;
        this.since = H;
        if (m.countIn > 0) {
          const bpm = this.metro.bpm > 0 ? this.metro.bpm : 100;
          this.countBeatLen = Math.round((60 / (bpm * this.tempo)) * sampleRate);
          this.countBeatsTotal = m.countIn;
          this.countIn = this.countBeatLen * m.countIn;
        }
        this.playing = true;
        break;
      case 'pause':
        this.playing = false;
        this.countIn = 0;
        this.grains = [];
        break;
      case 'seek':
        this.ana = Math.max(0, Math.min(m.pos, this.len));
        this.jumped = true;
        this.lastBeat = null;
        this.since = H;
        if (!this.playing) this.grains = [];
        this.report(true);
        break;
      case 'tempo': this.tempo = m.value; break;
      case 'pitch': this.pitch = Math.pow(2, m.semis / 12); break;
      case 'loop': this.loop = { on: !!m.on, a: m.a || 0, b: m.b || 0 }; break;
      case 'metro': Object.assign(this.metro, m.metro); this.lastBeat = null; break;
    }
  }

  // Mixed stereo sample at fractional source position -> this.mixL/mixR (float, -1..1)
  mixAt(pos, gains) {
    let L = 0, R = 0;
    if (pos >= 0 && pos < this.len - 1) {
      const i = pos | 0, f = pos - i, a = i << 1;
      const tr = this.tracks;
      for (let k = 0; k < tr.length; k++) {
        const g = gains[k];
        if (g === 0) continue;
        const d = tr[k];
        const l0 = d[a], r0 = d[a + 1];
        L += g * (l0 + f * (d[a + 2] - l0));
        R += g * (r0 + f * (d[a + 3] - r0));
      }
    }
    this.mixL = L * (1 / 32768);
    this.mixR = R * (1 / 32768);
  }

  monoAt(pos) { this.mixAt(pos, this.gCur); return this.mixL + this.mixR; }

  spawnGrain() {
    // loop / end handling
    if (this.loop.on && this.loop.b > this.loop.a && this.ana >= this.loop.b) {
      this.ana = this.loop.a;
      this.jumped = true;
      this.lastBeat = null;
    }
    if (this.ana >= this.len) {
      if (this.playing) { this.playing = false; this.port.postMessage({ type: 'ended' }); }
      return;
    }
    let start = this.ana;
    const p = this.pitch * this.rs;
    const stretched = Math.abs(this.tempo - 1) > 1e-4 || Math.abs(this.pitch - 1) > 1e-4 || Math.abs(this.rs - 1) > 1e-4;
    if (stretched && !this.jumped && this.grains.length) {
      // WSOLA: find the offset that best continues the previous grain.
      const natural = this.lastStart + H * p;
      const ref = this.ref, buf = this.buf;
      for (let k = 0; k < K; k++) ref[k] = this.monoAt(natural + k * KSTEP * p);
      const base = start - SEARCH;
      const span = 2 * SEARCH + Math.ceil(K * KSTEP * p) + 2;
      const n = Math.min(span, buf.length);
      for (let j = 0; j < n; j++) buf[j] = this.monoAt(base + j);
      let best = SEARCH, bestScore = -Infinity;
      const step = KSTEP * p;
      for (let d = 0; d <= 2 * SEARCH; d++) {
        let c = 0, e = 1e-9;
        for (let k = 0; k < K; k++) {
          const idx = (d + k * step + 0.5) | 0;
          if (idx >= n) break;
          const v = buf[idx];
          c += v * ref[k];
          e += v * v;
        }
        const s = c / Math.sqrt(e);
        if (s > bestScore) { bestScore = s; best = d; }
      }
      start = base + best;
    }
    this.jumped = false;
    this.grains.push({ start, age: 0 });
    this.lastStart = start;
    this.ana += H * this.tempo * this.rs;
  }

  triggerClick(accent) {
    this.click.left = Math.round(0.03 * sampleRate);
    this.click.total = this.click.left;
    this.click.freq = accent ? 1600 : 1000;
    this.click.amp = this.metro.vol * (accent ? 1 : 0.7);
    this.click.phase = 0;
  }

  clickSample() {
    const c = this.click;
    if (c.left <= 0) return 0;
    const env = c.left / c.total;
    c.left--;
    c.phase += (2 * Math.PI * c.freq) / sampleRate;
    return Math.sin(c.phase) * env * env * c.amp;
  }

  report(force) {
    this.blocks++;
    if (force || (this.blocks & 7) === 0) {
      const head = this.grains.length
        ? this.lastStart + Math.min(this.since, H) * this.tempo * this.rs
        : this.ana;
      this.port.postMessage({ type: 'pos', pos: Math.min(head, this.len), playing: this.playing, countIn: this.countIn > 0 });
    }
  }

  process(_inputs, outputs) {
    const out = outputs[0];
    const L = out[0], R = out[1] || out[0];
    const n = L.length;
    // gain ramps for this block
    const nt = this.gCur.length;
    for (let k = 0; k < nt; k++) {
      this.gStart[k] = this.gCur[k];
      const end = this.gCur[k] + (this.gTarget[k] - this.gCur[k]) * 0.35;
      const tgt = Math.abs(end - this.gTarget[k]) < 1e-4 ? this.gTarget[k] : end;
      this.gStep[k] = (tgt - this.gCur[k]) / n;
    }
    const gNow = this.gCur;

    for (let s = 0; s < n; s++) {
      let oL = 0, oR = 0;
      if (this.countIn > 0) {
        const elapsed = this.countBeatsTotal * this.countBeatLen - this.countIn;
        if (elapsed % this.countBeatLen === 0) this.triggerClick(elapsed === 0);
        this.countIn--;
        if (this.countIn === 0) this.jumped = true;
      } else if (this.playing && this.len > 0) {
        for (let k = 0; k < nt; k++) gNow[k] = this.gStart[k] + this.gStep[k] * s;
        if (this.since >= H) { this.since = 0; this.spawnGrain(); }
        const p = this.pitch * this.rs;
        const gr = this.grains;
        for (let i = gr.length - 1; i >= 0; i--) {
          const g = gr[i];
          const w = WIN[g.age];
          this.mixAt(g.start + g.age * p, gNow);
          oL += this.mixL * w; oR += this.mixR * w;
          if (++g.age >= G) gr.splice(i, 1);
        }
        this.since++;
        // metronome follows song time
        const m = this.metro;
        if (m.on && m.bpm > 0) {
          const head = this.lastStart + this.since * this.tempo * this.rs;
          const beatLen = (60 / m.bpm) * SRC_RATE;
          const b = Math.floor((head - m.offset) / beatLen);
          if (this.lastBeat !== null && b !== this.lastBeat && head >= m.offset) {
            this.triggerClick(((b % m.bpb) + m.bpb) % m.bpb === 0);
          }
          this.lastBeat = b;
        }
      } else if (this.grains.length) {
        // fade out after pause
        this.grains = [];
      }
      const c = this.clickSample();
      L[s] = oL + c;
      if (R !== L) R[s] = oR + c;
    }
    for (let k = 0; k < nt; k++) gNow[k] = this.gStart[k] + this.gStep[k] * n;
    this.report(false);
    return true;
  }
}

registerProcessor('yourbeat-player', YourBeatPlayer);

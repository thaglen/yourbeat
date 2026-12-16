// YourBeat stem separation worker: HT-Demucs 6-stem via onnxruntime-web.
import * as ort from './vendor/ort/ort.webgpu.min.mjs';
import { db } from './db.js';

const SEG = 343980;                 // model window (7.8 s at 44.1 kHz)
const STRIDE = Math.round(SEG * 0.75);
const MODEL_STEMS = ['drums', 'bass', 'other', 'vocals', 'guitar', 'piano'];
const MODELS = {
  webgpu: {
    url: 'https://huggingface.co/kramp/htdemucs-6s-webgpu-onnx/resolve/main/htdemucs_6s.onnx',
    size: 284797240,
  },
  // The CPU path uses the same constant-folded file: the original export has a ConstantOfShape
  // node the WASM build can't run unless the graph is folded at load time.
  wasm: {
    url: 'https://huggingface.co/kramp/htdemucs-6s-webgpu-onnx/resolve/main/htdemucs_6s.onnx',
    size: 284797240,
  },
};
const CACHE = 'yourbeat-models-v1';

ort.env.wasm.wasmPaths = new URL('./vendor/ort/', import.meta.url).href;
ort.env.wasm.numThreads = self.crossOriginIsolated ? Math.max(1, Math.min(4, (navigator.hardwareConcurrency || 2) - 1)) : 1;
ort.env.logLevel = 'error';

let cancelled = false;
const post = (m, t) => self.postMessage(m, t || []);

self.onmessage = async (e) => {
  const m = e.data;
  if (m.type === 'cancel') { cancelled = true; return; }
  if (m.type === 'modelStatus') { post({ type: 'modelStatus', cached: await cachedModels() }); return; }
  if (m.type === 'deleteModels') { await caches.delete(CACHE); post({ type: 'modelStatus', cached: [] }); return; }
  if (m.type === 'separate') {
    cancelled = false;
    beatReset();
    try {
      await separate(m);
    } catch (err) {
      post({ type: 'error', message: String((err && err.message) || err) });
    }
  }
};

async function cachedModels() {
  const c = await caches.open(CACHE);
  const out = [];
  for (const [k, v] of Object.entries(MODELS)) if (await c.match(v.url)) out.push(k);
  return out;
}

async function hasWebGPU() {
  try {
    if (!self.navigator.gpu) return false;
    const a = await navigator.gpu.requestAdapter();
    return !!a;
  } catch { return false; }
}

async function loadModelBytes(key) {
  const { url, size } = MODELS[key];
  const cache = await caches.open(CACHE);
  const hit = await cache.match(url);
  if (hit) {
    post({ type: 'progress', phase: 'load', value: 0, text: 'Loading the separation model…' });
    return new Uint8Array(await hit.arrayBuffer());
  }
  const res = await fetch(url, { mode: 'cors' });
  if (!res.ok) throw new Error(`Model download failed (${res.status})`);
  const total = Number(res.headers.get('content-length')) || size;
  const reader = res.body.getReader();
  let bytes = new Uint8Array(total);
  let got = 0, lastPost = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    if (cancelled) { reader.cancel(); throw new Error('Cancelled'); }
    if (got + value.length > bytes.length) {
      const bigger = new Uint8Array(Math.max(bytes.length * 1.5, got + value.length) | 0);
      bigger.set(bytes.subarray(0, got));
      bytes = bigger;
    }
    bytes.set(value, got);
    got += value.length;
    const now = performance.now();
    if (now - lastPost > 200) {
      lastPost = now;
      post({ type: 'progress', phase: 'download', value: got / total,
        text: `Downloading the separation model (one time only): ${(got / 1e6).toFixed(0)} of ${(total / 1e6).toFixed(0)} MB` });
    }
  }
  if (got !== bytes.length) bytes = bytes.slice(0, got);
  try {
    await cache.put(url, new Response(bytes, { headers: { 'content-type': 'application/octet-stream' } }));
  } catch (err) {
    post({ type: 'log', message: 'Could not cache model: ' + err });
  }
  return bytes;
}

async function createSession(backend, lowMemory) {
  let bytes = await loadModelBytes(backend);
  post({ type: 'progress', phase: 'load', value: 0, text: 'Starting the separation model…' });
  const opts = { executionProviders: [backend === 'webgpu' ? 'webgpu' : 'wasm'], graphOptimizationLevel: 'all' };
  if (lowMemory) {
    // Lighter graph optimisation and no memory arena to keep the peak lower.
    opts.graphOptimizationLevel = 'basic';
    opts.enableCpuMemArena = false;
    opts.enableMemPattern = false;
  }
  const session = await ort.InferenceSession.create(bytes, opts);
  bytes = null;
  return session;
}

async function separate({ songId, audio, length, backend: wanted, lowMemory }) {
  const src = new Int16Array(audio); // interleaved stereo
  const N = length;
  let backend = wanted && wanted !== 'auto' ? wanted
    : lowMemory ? 'wasm' : ((await hasWebGPU()) ? 'webgpu' : 'wasm');
  let session;
  try {
    session = await createSession(backend, lowMemory);
  } catch (err) {
    if (backend !== 'webgpu' || cancelled) throw err;
    post({ type: 'log', message: 'WebGPU failed, using CPU: ' + err });
    backend = 'wasm';
    session = await createSession(backend, lowMemory);
  }
  post({ type: 'backend', backend, threads: ort.env.wasm.numThreads });
  const inName = session.inputNames[0];
  const outName = session.outputNames[0];

  // normalisation like demucs: (x - mean) / std of the mono reference
  let sum = 0, sum2 = 0;
  for (let i = 0; i < N; i++) { const v = (src[2 * i] + src[2 * i + 1]) / 65536; sum += v; sum2 += v * v; }
  const mean = sum / N;
  const std = Math.sqrt(Math.max(sum2 / N - mean * mean, 1e-10));

  // triangular overlap-add weights
  const W = new Float32Array(SEG);
  const half = SEG >> 1;
  for (let i = 0; i < SEG; i++) W[i] = (i < half ? i + 1 : SEG - i) / half;

  const acc = new Float32Array(12 * SEG);
  const wsum = new Float32Array(SEG);
  const input = new Float32Array(2 * SEG);
  const nSeg = Math.max(1, Math.ceil(Math.max(N - SEG, 0) / STRIDE) + 1);
  const t0 = performance.now();

  for (let s = 0, off = 0; s < nSeg; s++, off += STRIDE) {
    if (cancelled) { session.release?.(); throw new Error('Cancelled'); }
    input.fill(0);
    const n = Math.min(SEG, N - off);
    for (let i = 0; i < n; i++) {
      input[i] = (src[2 * (off + i)] / 32768 - mean) / std;
      input[SEG + i] = (src[2 * (off + i) + 1] / 32768 - mean) / std;
    }
    const res = await session.run({ [inName]: new ort.Tensor('float32', input, [1, 2, SEG]) });
    const y = await res[outName].getData?.() ?? res[outName].data;
    for (let c = 0; c < 12; c++) {
      const a = c * SEG;
      for (let i = 0; i < n; i++) acc[a + i] += W[i] * y[a + i];
    }
    for (let i = 0; i < n; i++) wsum[i] += W[i];
    res[outName].dispose?.();

    // finalise samples no later segment will touch
    const last = s === nSeg - 1;
    const fin = last ? n : Math.min(STRIDE, n);
    const chunk = [];
    for (let st = 0; st < 6; st++) {
      const out = new Int16Array(fin * 2);
      for (let ch = 0; ch < 2; ch++) {
        const a = (st * 2 + ch) * SEG;
        for (let i = 0; i < fin; i++) {
          let v = (acc[a + i] / wsum[i]) * std + mean / 6;
          v = v * 32767;
          out[2 * i + ch] = v > 32767 ? 32767 : v < -32768 ? -32768 : v;
        }
      }
      chunk.push(out);
    }
    // save this piece straight to storage so the whole song never sits in memory twice
    await db.putAudio(`${songId}:stemchunk:${s}`, { off, n: fin, stems: chunk });
    beatFeed(chunk[0], fin);
    if (!last) {
      for (let c = 0; c < 12; c++) {
        const a = c * SEG;
        acc.copyWithin(a, a + STRIDE, a + SEG);
        acc.fill(0, a + SEG - STRIDE, a + SEG);
      }
      wsum.copyWithin(0, STRIDE, SEG);
      wsum.fill(0, SEG - STRIDE, SEG);
    }
    const el = (performance.now() - t0) / 1000;
    const left = (el / (s + 1)) * (nSeg - s - 1);
    post({ type: 'progress', phase: 'separate', value: (s + 1) / nSeg,
      text: `Separating: part ${s + 1} of ${nSeg}, about ${fmtTime(left)} left` });
  }
  await session.release?.();

  const beat = estimateBeatFromEnv(beatEnv);
  post({ type: 'done', backend, chunks: nSeg, order: MODEL_STEMS, beat, seconds: (performance.now() - t0) / 1000 });
}

// onset envelope collected piece by piece from the drum stem (10 ms frames)
let beatEnv = [], beatPrev = 0, beatCarry = 0, beatAccE = 0;
function beatReset() { beatEnv = []; beatPrev = 0; beatCarry = 0; beatAccE = 0; }
function beatFeed(drums, n) {
  for (let i = 0; i < n; i++) {
    const v = drums[2 * i] + drums[2 * i + 1];
    beatAccE += v * v;
    if (++beatCarry === 441) {
      const e = Math.log1p(beatAccE / 441 / 1e5);
      beatEnv.push(Math.max(0, e - beatPrev));
      beatPrev = e; beatCarry = 0; beatAccE = 0;
    }
  }
}

function fmtTime(s) {
  if (!isFinite(s)) return '…';
  if (s < 60) return `${Math.ceil(s)} s`;
  return `${Math.floor(s / 60)} min ${Math.round(s % 60)} s`;
}

// Tempo and first-beat estimate from the drum stem (onset autocorrelation).
export function estimateBeatFromEnv(envIn) {
  const HOP = 441; // 10 ms
  const F = envIn.length;
  if (F < 400) return null;
  const env = Float32Array.from(envIn);
  let m = 0; for (let f = 0; f < F; f++) m += env[f]; m /= F;
  for (let f = 0; f < F; f++) env[f] -= m;
  const minLag = 30, maxLag = 100; // 200..60 BPM
  const ac = new Float32Array(maxLag + 2);
  for (let lag = minLag - 1; lag <= maxLag + 1; lag++) {
    let c = 0; for (let f = 0; f + lag < F; f++) c += env[f] * env[f + lag];
    ac[lag] = c / (F - lag);
  }
  let best = minLag, bestScore = -Infinity;
  for (let lag = minLag; lag <= maxLag; lag++) {
    const bpm = 6000 / lag;
    const pref = Math.exp(-0.5 * Math.pow(Math.log2(bpm / 115) / 0.6, 2));
    const s = ac[lag] * pref;
    if (s > bestScore) { bestScore = s; best = lag; }
  }
  const y0 = ac[best - 1], y1 = ac[best], y2 = ac[best + 1];
  const den = y0 - 2 * y1 + y2;
  const lag = best + (den !== 0 ? 0.5 * (y0 - y2) / den : 0);
  const bpm = Math.round((6000 / lag) * 10) / 10;
  let bestPh = 0, bestSum = -Infinity;
  for (let ph = 0; ph < best; ph++) {
    let s = 0; for (let f = ph; f < F; f += lag) s += env[Math.round(f)] || 0;
    if (s > bestSum) { bestSum = s; bestPh = ph; }
  }
  return { bpm, offset: bestPh * HOP };
}

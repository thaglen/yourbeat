"""Split a song into 6 stems with the YourBeat HT-Demucs ONNX model, mirroring Separator.swift.
usage: split.py model.onnx segment input.wav outdir"""
import sys, time, numpy as np, soundfile as sf, onnxruntime as ort

model, SEG, src, out = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
x, sr = sf.read(src, dtype="float32", always_2d=True)
assert sr == 44100
if x.shape[1] == 1: x = np.repeat(x, 2, 1)
x = x[:, :2].T.copy()  # (2, N)
N = x.shape[1]
mono = x.mean(0).astype(np.float64)
mean = float(mono.mean()); std = max(float(np.sqrt(max((mono ** 2).mean() - mean * mean, 1e-10))), 1e-5)
STRIDE = int(round(SEG * 0.75)); half = SEG // 2
W = np.array([(i + 1 if i < half else SEG - i) / half for i in range(SEG)], dtype=np.float32)
so = ort.SessionOptions(); so.intra_op_num_threads = 4
sess = ort.InferenceSession(model, so, providers=["CPUExecutionProvider"])
iname = sess.get_inputs()[0].name
acc = np.zeros((6, 2, N + SEG), np.float32); wsum = np.zeros(N + SEG, np.float32)
nseg = max(1, int(np.ceil(max(N - SEG, 0) / STRIDE)) + 1)
t0 = time.time()
for s in range(nseg):
    off = s * STRIDE; n = min(SEG, N - off)
    inp = np.zeros((1, 2, SEG), np.float32)
    inp[0, :, :n] = (x[:, off:off + n] - mean) / std
    y = sess.run(None, {iname: inp})[0][0]  # (6,2,SEG)
    acc[:, :, off:off + n] += W[:n] * y[:, :, :n]
    wsum[off:off + n] += W[:n]
    print(f"part {s+1}/{nseg} {time.time()-t0:.0f}s", flush=True)
stems = np.clip(acc[:, :, :N] / wsum[:N] * std + mean / 6, -1, 1)
for k in range(6):
    sf.write(f"{out}/stem{k}.wav", stems[k].T, sr, subtype="FLOAT")

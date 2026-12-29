"""Encode split demo songs as m4a and write Demos/demos.json for the app bundle.
usage: demos_package.py songs.json srcdir outdir
songs.json: [{"slug", "name", "artist", "credit"}], audio in srcdir/<slug>/{original,stem0..5}.wav (stems from demos_split.py)"""
import sys, os, json, subprocess, numpy as np, soundfile as sf

songs, src, out = json.load(open(sys.argv[1])), sys.argv[2], sys.argv[3]
os.makedirs(out, exist_ok=True)
demos = []
for e in songs:
    d, slug = e["slug"], e["slug"]
    x, sr = sf.read(f"{src}/{d}/original.wav", dtype="float32", always_2d=True)
    n = len(x)
    # same as PeakBuilder: 800 buckets of max (|l|+|r|)/2
    fpb = max(1, n // 800)
    v = np.minimum(1, (np.abs(x[:, 0]) + np.abs(x[:, 1])) / 2)
    idx = np.minimum(799, np.arange(n) // fpb)
    peaks = np.zeros(800, np.float32); np.maximum.at(peaks, idx, v)
    od = f"{out}/{slug}"; os.makedirs(od, exist_ok=True)
    for f, br in [("original", "192k")] + [(f"stem{k}", "128k") for k in range(6)]:
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", f"{src}/{d}/{f}.wav", "-c:a", "aac", "-b:a", br,
                        "-movflags", "+faststart", f"{od}/{f}.m4a"], check=True)
    demos.append({"slug": slug, "name": e["name"], "artist": e["artist"], "credit": e["credit"], "length": n,
                  "peaks": [round(float(p), 3) for p in peaks]})
    print(slug, n, flush=True)
json.dump({"version": 1, "demos": demos}, open(f"{out}/demos.json", "w"), separators=(",", ":"))

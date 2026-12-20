"""Encode split demo songs as m4a and write Demos/demos.json for the app bundle.
usage: package.py srcdir outdir   (srcdir/<slug>/{original,stem0..5}.wav, names from NAMES)"""
import sys, os, json, subprocess, numpy as np, soundfile as sf

NAMES = {
    "Alive_-_The_Soundlings": ("alive", "Alive", "The Soundlings"),
    "All_On_You_-_Anno_Domini_Beats": ("all-on-you", "All On You", "Anno Domini Beats"),
    "Breaking_-_Anno_Domini_Beats": ("breaking", "Breaking", "Anno Domini Beats"),
    "Neon_Green_feat_Dasha_-_Golden_Palms": ("neon-green", "Neon Green (feat. Dasha)", "Golden Palms"),
    "Sugar_-_Anno_Domini_Beats": ("sugar", "Sugar", "Anno Domini Beats"),
}
src, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
demos = []
for d, (slug, name, artist) in NAMES.items():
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
    demos.append({"slug": slug, "name": name, "artist": artist, "length": n,
                  "peaks": [round(float(p), 3) for p in peaks]})
    print(slug, n, flush=True)
json.dump({"version": 1, "demos": demos}, open(f"{out}/demos.json", "w"), separators=(",", ":"))

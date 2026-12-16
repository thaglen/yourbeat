# YourBeat

A practice tool for musicians that runs as a web app on iPhone, iPad and computers.

- Import a song (MP3, M4A, WAV, AIFF), or record one through the mic with **Listen and record**.
- Split it on the device into 6 stems: vocals, guitar, bass, drums, piano and other (HT-Demucs 6-stem, via onnxruntime-web).
- Mixer with volume, mute and solo per stem, plus *Play along* (mute your part) and *Isolate* (hear only one part).
- Slow down without changing pitch (25–150%), and shift the key by ±12 semitones.
- A-B loop, named markers, loop between markers.
- Metronome that follows the song (tempo estimated from the drums, tap tempo, "Beat 1 is now"), and count-in.
- Saved mixes per song.
- Export and import stem packs (`.yourbeat`) to split on a computer and practice on the phone.

Live at https://thaglen.github.io/yourbeat/

## Install on iPhone
Open the site in Safari, tap **Share → Add to Home Screen**, then open YourBeat from the Home Screen.

## Getting songs in
Apple Music streaming tracks are copy-protected and can't be imported or recorded. Songs bought on the iTunes Store are DRM-free: download them in the Apple Music app on a computer, copy the `.m4a` to iCloud Drive, and import it from Files.

## Structure
| File | What it does |
|---|---|
| `index.html`, `styles.css`, `app.js` | UI |
| `db.js` | IndexedDB storage for songs and stems (int16) |
| `player.worklet.js` | AudioWorklet engine: stem mixing, WSOLA time-stretch and pitch shift, loop, metronome, count-in |
| `separator.worker.js` | Chunked overlap-add stem separation with onnxruntime-web (WebGPU or WASM), tempo estimate |
| `sw.js` | Offline cache and cross-origin isolation headers (multi-threaded WASM) |

No build step. The model is downloaded on first use from Hugging Face and cached:
[kramp/htdemucs-6s-webgpu-onnx](https://huggingface.co/kramp/htdemucs-6s-webgpu-onnx), used for both WebGPU and CPU (WASM).
MIT-licensed, based on Demucs by Meta AI. On iPhone and iPad the CPU engine with a low-memory setup is the default.

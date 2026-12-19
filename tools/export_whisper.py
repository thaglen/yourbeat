"""Export Whisper large-v3-turbo for on-device lyric writing in YourBeat (ONNX Runtime on iOS).

Files written to OUT:
  whisper_encoder.onnx  input_features [1,128,3000] -> cross_k, cross_v [L,H,1500,64]
                        (the encoder plus every decoder layer's cross-attention keys and values, computed once per window)
  whisper_decoder.onnx  tokens [1,n] int64, self_k/self_v [L,H,448,64] (cache, fixed size), offset [1] int64, cross_k, cross_v
                        -> logits [1,V] for the last token, new_k/new_v [L,H,n,64] for the n new tokens
  whisper_mel.bin       128 x 201 float32 mel filter bank (as Whisper's feature extractor)
  whisper_vocab.bin     for each token id: uint16 length + the token's UTF-8 bytes
  whisper_config.json   special token ids, suppressed tokens, sizes
  whisper_test.wav      16 kHz test clip (LibriSpeech, CC BY 4.0) and whisper_test.txt with the reference transcript

Weights are int8 (dynamic quantization). The token embedding table is stored as int8 with a scale per row.
Then the exported pipeline is checked against the original model on the test clips.
"""
import json, os, struct, sys
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

MODEL = "openai/whisper-large-v3-turbo"
OUT = sys.argv[1] if len(sys.argv) > 1 else "whisper"
CACHE = 448
os.makedirs(OUT, exist_ok=True)
TMP = "whisper_tmp"
os.makedirs(f"{TMP}/enc", exist_ok=True); os.makedirs(f"{TMP}/dec", exist_ok=True)

from transformers import WhisperForConditionalGeneration, WhisperProcessor

proc = WhisperProcessor.from_pretrained(MODEL)
model = WhisperForConditionalGeneration.from_pretrained(MODEL, torch_dtype=torch.float32).eval()
cfg = model.config
L, H, D = cfg.decoder_layers, cfg.decoder_attention_heads, cfg.d_model
HD = D // H
print(f"decoder layers {L}, heads {H}, width {D}, encoder layers {cfg.encoder_layers}, mel bins {cfg.num_mel_bins}")


class Encoder(nn.Module):
    def __init__(self, m):
        super().__init__()
        self.enc = m.model.encoder
        self.layers = m.model.decoder.layers

    def forward(self, input_features):
        h = self.enc(input_features).last_hidden_state  # [1,1500,D]
        ks, vs = [], []
        for layer in self.layers:
            a = layer.encoder_attn
            ks.append(a.k_proj(h).view(1, -1, H, HD).transpose(1, 2)[0])
            vs.append(a.v_proj(h).view(1, -1, H, HD).transpose(1, 2)[0])
        return torch.stack(ks), torch.stack(vs)  # [L,H,1500,HD]


class Decoder(nn.Module):
    def __init__(self, m):
        super().__init__()
        dec = m.model.decoder
        self.layers = dec.layers
        self.ln = dec.layer_norm
        self.pos = dec.embed_positions.weight  # [448,D]
        w = dec.embed_tokens.weight.detach()
        scale = w.abs().amax(dim=1, keepdim=True).clamp(min=1e-8) / 127
        self.register_buffer("emb_q", torch.round(w / scale).to(torch.int8))
        self.register_buffer("emb_s", scale)
        self.head = nn.Linear(D, w.shape[0], bias=False)
        self.head.weight = nn.Parameter(w.clone())
        self.scale = HD ** -0.5

    def attend(self, q, k, v, mask=None):
        s = torch.matmul(q, k.transpose(-1, -2))
        if mask is not None:
            s = s + mask
        return torch.matmul(torch.softmax(s, dim=-1), v)

    def forward(self, tokens, self_k, self_v, offset, cross_k, cross_v):
        n = tokens.shape[1]
        ar = torch.arange(n, device=tokens.device)
        pos = offset + ar  # [n]
        x = self.emb_q[tokens[0]].float() * self.emb_s[tokens[0]] + self.pos[pos]
        x = x.unsqueeze(0)  # [1,n,D]
        # mask over [cache (CACHE) | new (n)]: cache slots < offset, and new tokens causally
        cache_ok = torch.arange(CACHE, device=tokens.device).unsqueeze(0) < offset  # [1,CACHE] -> broadcast [n,CACHE]
        cache_ok = cache_ok.expand(n, CACHE)
        new_ok = ar.unsqueeze(0) <= ar.unsqueeze(1)  # [n,n]
        ok = torch.cat([cache_ok, new_ok], dim=1)
        mask = torch.where(ok, torch.zeros((), dtype=torch.float32), torch.full((), -1e9, dtype=torch.float32))
        new_ks, new_vs = [], []
        for i, layer in enumerate(self.layers):
            h = layer.self_attn_layer_norm(x)
            a = layer.self_attn
            q = (a.q_proj(h) * self.scale).view(1, n, H, HD).transpose(1, 2)[0]  # [H,n,HD]
            k = a.k_proj(h).view(1, n, H, HD).transpose(1, 2)[0]
            v = a.v_proj(h).view(1, n, H, HD).transpose(1, 2)[0]
            new_ks.append(k); new_vs.append(v)
            K = torch.cat([self_k[i], k], dim=1)
            V = torch.cat([self_v[i], v], dim=1)
            o = self.attend(q, K, V, mask).transpose(0, 1).reshape(1, n, D)
            x = x + a.out_proj(o)
            h = layer.encoder_attn_layer_norm(x)
            c = layer.encoder_attn
            q = (c.q_proj(h) * self.scale).view(1, n, H, HD).transpose(1, 2)[0]
            o = self.attend(q, cross_k[i], cross_v[i]).transpose(0, 1).reshape(1, n, D)
            x = x + c.out_proj(o)
            h = layer.final_layer_norm(x)
            x = x + layer.fc2(F.gelu(layer.fc1(h)))
        last = self.ln(x[:, -1])
        return self.head(last), torch.stack(new_ks), torch.stack(new_vs)


enc, dec = Encoder(model).eval(), Decoder(model).eval()
mel_bins = cfg.num_mel_bins

with torch.no_grad():
    feats = torch.zeros(1, mel_bins, 3000)
    # over 2 GB in float32: torch writes the weights as external data files next to it
    torch.onnx.export(enc, (feats,), f"{TMP}/enc/enc_fp32.onnx", input_names=["input_features"],
                      output_names=["cross_k", "cross_v"], opset_version=17)
    ck, cv = enc(feats)
    toks = torch.tensor([[1, 2, 3]], dtype=torch.long)
    sk = torch.zeros(L, H, CACHE, HD); sv = torch.zeros(L, H, CACHE, HD)
    off = torch.tensor([0], dtype=torch.long)
    torch.onnx.export(dec, (toks, sk, sv, off, ck, cv), f"{TMP}/dec/dec_fp32.onnx",
                      input_names=["tokens", "self_k", "self_v", "offset", "cross_k", "cross_v"],
                      output_names=["logits", "new_k", "new_v"],
                      dynamic_axes={"tokens": {1: "n"}, "new_k": {2: "n"}, "new_v": {2: "n"}}, opset_version=17)

from onnxruntime.quantization import quantize_dynamic, QuantType
quantize_dynamic(f"{TMP}/enc/enc_fp32.onnx", f"{OUT}/whisper_encoder.onnx", weight_type=QuantType.QInt8,
                 op_types_to_quantize=["MatMul", "Gemm"], use_external_data_format=False)
quantize_dynamic(f"{TMP}/dec/dec_fp32.onnx", f"{OUT}/whisper_decoder.onnx", weight_type=QuantType.QInt8,
                 op_types_to_quantize=["MatMul", "Gemm"])
import shutil
shutil.rmtree(TMP)
for f in ["whisper_encoder.onnx", "whisper_decoder.onnx"]:
    print(f, os.path.getsize(f"{OUT}/{f}") / 1e6, "MB")

# mel filters, vocabulary, config
fe = proc.feature_extractor
mel = np.asarray(fe.mel_filters, dtype=np.float32)  # [201,128] in transformers
if mel.shape[0] != mel_bins:
    mel = mel.T
assert mel.shape == (mel_bins, 201), mel.shape
mel.tofile(f"{OUT}/whisper_mel.bin")

tok = proc.tokenizer
from transformers.models.gpt2.tokenization_gpt2 import bytes_to_unicode
byte_dec = {v: k for k, v in bytes_to_unicode().items()}
V = model.get_output_embeddings().weight.shape[0]
with open(f"{OUT}/whisper_vocab.bin", "wb") as fh:
    for i in range(V):
        t = tok.convert_ids_to_tokens(i)
        if t is None:
            b = b""
        elif t.startswith("<|") and t.endswith("|>"):
            b = b""  # special tokens print as nothing
        else:
            b = bytes(byte_dec.get(c, 32) for c in t)
        fh.write(struct.pack("<H", len(b)) + b)

gen = model.generation_config
conf = {
    "vocab": V, "layers": L, "heads": H, "head_dim": HD, "cache": CACHE, "mel_bins": mel_bins,
    "sot": tok.convert_tokens_to_ids("<|startoftranscript|>"),
    "eot": tok.convert_tokens_to_ids("<|endoftext|>"),
    "en": tok.convert_tokens_to_ids("<|en|>"),
    "transcribe": tok.convert_tokens_to_ids("<|transcribe|>"),
    "no_timestamps": tok.convert_tokens_to_ids("<|notimestamps|>"),
    "no_speech": tok.convert_tokens_to_ids("<|nospeech|>") if "<|nospeech|>" in tok.get_vocab() else -1,
    "timestamp_begin": tok.convert_tokens_to_ids("<|0.00|>"),
    "suppress": list(gen.suppress_tokens or []),
    "begin_suppress": list(gen.begin_suppress_tokens or []),
}
json.dump(conf, open(f"{OUT}/whisper_config.json", "w"), indent=1)
print(conf | {"suppress": len(conf["suppress"])})

# ---- check: the exported, quantized pipeline against the original model on test clips
import onnxruntime as ort
from datasets import load_dataset
ds = load_dataset("hf-internal-testing/librispeech_asr_dummy", "clean", split="validation")
so = ort.SessionOptions(); so.intra_op_num_threads = 4
es = ort.InferenceSession(f"{OUT}/whisper_encoder.onnx", so)
ds_ = ort.InferenceSession(f"{OUT}/whisper_decoder.onnx", so)
TB = conf["timestamp_begin"]


def log_mel(audio):
    """Same as the Swift code: 400-point DFT, hop 160, Hann, power, mel, log10, clamp, scale."""
    x = np.zeros(480000, dtype=np.float32); x[:min(len(audio), 480000)] = audio[:480000]
    x = np.pad(x, (200, 200), mode="reflect")
    win = (0.5 - 0.5 * np.cos(2 * np.pi * np.arange(400) / 400)).astype(np.float32)
    frames = np.lib.stride_tricks.sliding_window_view(x, 400)[::160][:3000] * win
    spec = np.abs(np.fft.rfft(frames, axis=1)) ** 2  # [3000,201]
    m = np.log10(np.maximum(mel @ spec.T, 1e-10))
    m = np.maximum(m, m.max() - 8.0)
    return ((m + 4.0) / 4.0).astype(np.float32)[None]


def pick(lg, step, hist, last_step):
    """Mirror of the Swift timestamp rules (Whisper.Engine.pick)."""
    V = len(lg)
    lg[conf["suppress"] + [conf["no_timestamps"], conf["sot"], conf["en"], conf["transcribe"]]] = -np.inf
    if step == 0:
        lg[conf["begin_suppress"]] = -np.inf
        lg[:TB] = -np.inf
        lg[TB + 51:] = -np.inf
    else:
        last = hist[-1] >= TB
        penult = len(hist) < 2 or hist[-2] >= TB
        if last:
            if penult: lg[TB:] = -np.inf
            else: lg[:conf["eot"]] = -np.inf
        ts = [t for t in hist if t >= TB]
        if ts:
            frm = ts[-1] if (last and not penult) else ts[-1] + 1
            lg[TB:frm] = -np.inf
        lg[TB + last_step + 1:] = -np.inf
    m = lg.max(); lse = m + np.log(np.exp(lg - m).sum())
    lp = lg - lse
    ts_sum = np.exp(lp[TB:]).sum()
    text = lp[:TB]
    if ts_sum > 0 and np.log(ts_sum) > text.max():
        return TB + int(np.argmax(lp[TB:]))
    return int(np.argmax(text))


def transcribe(audio, timestamps=True):
    ck, cv = es.run(None, {"input_features": log_mel(audio)})
    sk = np.zeros((L, H, CACHE, HD), np.float32); sv = np.zeros_like(sk)
    toks = [conf["sot"], conf["en"], conf["transcribe"]] + ([] if timestamps else [conf["no_timestamps"]])
    off, out, inp = 0, [], toks
    last_step = min(int(np.ceil(len(audio) / 16000 / 0.02)), 1500)
    for step in range(200):
        lg, nk, nv = ds_.run(None, {"tokens": np.array([inp], np.int64), "self_k": sk, "self_v": sv,
                                    "offset": np.array([off], np.int64), "cross_k": ck, "cross_v": cv})
        n = len(inp)
        sk[:, :, off:off + n] = nk; sv[:, :, off:off + n] = nv; off += n
        lg = lg[0].astype(np.float64)
        if timestamps:
            t = pick(lg, step, out, last_step)
        else:
            lg[conf["suppress"]] = -np.inf; lg[TB:] = -np.inf
            if step == 0: lg[conf["begin_suppress"]] = -np.inf
            t = int(np.argmax(lg))
        if t == conf["eot"]:
            break
        out.append(t); inp = [t]
    stamps = [round((t - TB) * 0.02, 2) for t in out if t >= TB]
    text = tok.decode([t for t in out if t < conf["eot"]], skip_special_tokens=True).strip()
    return text, stamps


def norm(s):
    return "".join(c for c in s.lower() if c.isalnum() or c == " ").split()


def wer(ref, hyp):
    r, h = norm(ref), norm(hyp)
    d = list(range(len(h) + 1))
    for i in range(1, len(r) + 1):
        p, d[0] = d[0], i
        for j in range(1, len(h) + 1):
            p, d[j] = d[j], min(d[j] + 1, d[j - 1] + 1, p + (r[i - 1] != h[j - 1]))
    return d[len(h)] / max(1, len(r))


errs, errs_ref = [], []
for k in range(6):
    s = ds[k]
    a = np.asarray(s["audio"]["array"], dtype=np.float32)
    ours, stamps = transcribe(a)
    plain, _ = transcribe(a, timestamps=False)
    print(f"        plain {plain}\n        stamps {stamps}")
    f = proc(a, sampling_rate=16000, return_tensors="pt").input_features
    with torch.no_grad():
        ref_ids = model.generate(f, language="en", task="transcribe")
    theirs = proc.batch_decode(ref_ids, skip_special_tokens=True)[0].strip()
    errs.append(wer(s["text"], ours)); errs_ref.append(wer(s["text"], theirs))
    print(f"clip {k}: ours  {ours}\n        model {theirs}\n        truth {s['text']}")
    if k == 0:
        import wave
        with wave.open(f"{OUT}/whisper_test.wav", "wb") as w:
            w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
            w.writeframes((np.clip(a, -1, 1) * 32767).astype("<i2").tobytes())
        open(f"{OUT}/whisper_test.txt", "w").write(s["text"])
print(f"WER exported int8 {np.mean(errs):.3f}, original fp32 {np.mean(errs_ref):.3f}")
assert np.mean(errs) <= np.mean(errs_ref) + 0.05, "the exported model is much worse than the original"

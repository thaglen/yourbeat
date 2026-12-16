"""Export HT-Demucs 6-stem to ONNX for the YourBeat iPhone app.

Uses the demucs-onnx exporter (real-valued STFT, ONNX-friendly attention), with two changes
that cut the memory needed on a phone:
  * attention is computed in chunks of query rows, so the big (heads x T x T) score matrix
    never exists in full (mathematically identical; the exporter's parity checks still run);
  * optionally a shorter segment (window) length.

Usage: python export_models.py OUT_DIR SEGMENT_SECONDS [SEGMENT_SECONDS ...]
"""
import sys
from pathlib import Path

import torch
import torch.nn.functional as F
from demucs_onnx.export import exporter
from demucs_onnx.export import patch as patch_mod

CHUNK = 448


def chunked_mha_forward(self_, query, key, value, key_padding_mask=None, need_weights=True,
                        attn_mask=None, average_attn_weights=True, is_causal=False):
    assert key_padding_mask is None, "htdemucs does not use key_padding_mask"
    if self_.batch_first:
        query, key, value = query.transpose(0, 1), key.transpose(0, 1), value.transpose(0, 1)
    tgt_len, bsz, embed_dim = query.shape
    src_len = key.shape[0]
    num_heads = self_.num_heads
    head_dim = embed_dim // num_heads
    scaling = head_dim ** -0.5
    if self_._qkv_same_embed_dim:
        w, b = self_.in_proj_weight, self_.in_proj_bias
        w_q, w_k, w_v = w.chunk(3, dim=0)
        b_q, b_k, b_v = b.chunk(3, dim=0) if b is not None else (None, None, None)
        q, k, v = F.linear(query, w_q, b_q), F.linear(key, w_k, b_k), F.linear(value, w_v, b_v)
    else:
        bias = self_.in_proj_bias
        q = F.linear(query, self_.q_proj_weight, bias[:embed_dim] if bias is not None else None)
        k = F.linear(key, self_.k_proj_weight, bias[embed_dim:2 * embed_dim] if bias is not None else None)
        v = F.linear(value, self_.v_proj_weight, bias[2 * embed_dim:] if bias is not None else None)
    q = q.contiguous().view(tgt_len, bsz * num_heads, head_dim).transpose(0, 1) * scaling
    k = k.contiguous().view(src_len, bsz * num_heads, head_dim).transpose(0, 1)
    v = v.contiguous().view(src_len, bsz * num_heads, head_dim).transpose(0, 1)
    kt = k.transpose(1, 2)
    outs = []
    for s in range(0, tgt_len, CHUNK):
        wts = torch.bmm(q[:, s:s + CHUNK], kt)
        if attn_mask is not None:
            wts = wts + attn_mask[s:s + CHUNK]
        outs.append(torch.bmm(F.softmax(wts, dim=-1), v))
    out = torch.cat(outs, dim=1)
    out = out.transpose(0, 1).contiguous().view(tgt_len, bsz, embed_dim)
    out = self_.out_proj(out)
    if self_.batch_first:
        out = out.transpose(0, 1)
    return out, None


patch_mod.onnx_friendly_mha_forward = chunked_mha_forward

_orig_load = exporter._load_checkpoint
SEGMENT = [None]


def _load_with_segment(checkpoint, *, verbose):
    bag, subs, sources = _orig_load(checkpoint, verbose=verbose)
    for m in (subs or [bag]):
        m.segment = float(SEGMENT[0])
    return bag, subs, sources


exporter._load_checkpoint = _load_with_segment

if __name__ == "__main__":
    out_dir = Path(sys.argv[1])
    out_dir.mkdir(parents=True, exist_ok=True)
    for seg in sys.argv[2:]:
        SEGMENT[0] = float(seg)
        name = f"htdemucs_6s_seg{seg.replace('.', 'p')}.onnx"
        exporter.export_to_onnx("htdemucs_6s", out_dir / name, segment_seconds=float(seg), parity_check=True)
        print("wrote", name, (out_dir / name).stat().st_size)

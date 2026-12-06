"""Builds BarTune Music Aligner: LyricsAligner-NeuralEngine.mlpackage and LyricsAligner-GPU.mlpackage.

Converts mrfakename/w2v-bert-2.0-music-lyrics-ctc (MIT; fine-tuned by mrfakename from Meta's w2v-BERT 2.0, MIT;
Conformer, CTC over 921 tokens) for a fixed 24 s
window of 16 kHz mono audio, with 8-bit weights (about 560 MB each). The model's SeamlessM4T filterbank front end is
built into the package (fp32), followed by the encoder (fp16). Each package carries the settings the app reads from
its creator metadata: `bartune.vocab` and `bartune.separator` (mapped onto the aligner's letters), `bartune.onsetShift`
(the model's letter peaks land about 60 ms late) and `bartune.spikeAllowance` (it emits short letter spikes).

The two packages differ only in how attention adds its relative-position scores (distances clipped to -64..+8):
- GPU: a Transformer-XL relative shift over a (2L-1)-wide table, which flattens each layer's scores into one
  L x 2L row the Neural Engine cannot run.
- Neural Engine: the same scores from a narrow band shifted per 64-row block plus one clipped value per row, so
  every tensor fits the Neural Engine.
Both match the original attention exactly (checked below with `--check`).

usage:
  python3.12 -m venv .venv && .venv/bin/pip install torch==2.7.0 transformers==4.57.6 coremltools==9.0
  .venv/bin/python scripts/convert-music-lyrics-aligner.py <out-dir> [--check]
Zip each package (`ditto -c -k --keepParent`), publish both as the `lyrics-aligner-model-N` pre-release and update
`AlignerModelVariant.downloadSHA256` and `downloadSizeDescription`.
"""
import json
import math
import sys

import coremltools as ct
import coremltools.optimize as cto
import numpy as np
import torch
import torch.nn.functional as F
from transformers import Wav2Vec2BertForCTC, Wav2Vec2BertProcessor
from transformers.models.wav2vec2_bert import modeling_wav2vec2_bert as w2vbert

MODEL = "mrfakename/w2v-bert-2.0-music-lyrics-ctc"
WINDOW_SAMPLES = 24 * 16000
FRAME, HOP, NFFT = 400, 160, 512
FRAMES = ((WINDOW_SAMPLES - FRAME) // HOP + 1) // 2  # filterbank frames are stacked in pairs
SETTINGS = {"bartune.separator": "|", "bartune.onsetShift": "-0.06", "bartune.spikeAllowance": "0.5"}


def shifted_scores(query, table, left, right, length, heads):
    """Relative-position scores via a (2L-1)-row distance table and a Transformer-XL relative shift."""
    extended = torch.cat([table[:1].expand(length - 1 - left, -1), table, table[-1:].expand(length - 1 - right, -1)])
    rel = torch.matmul(query, extended.t())  # column k is distance k - (L - 1)
    flat = F.pad(rel, (0, 1)).reshape(1, heads, length * 2 * length)
    return flat[:, :, length - 1:length - 1 + length * (2 * length - 1)].reshape(1, heads, length, 2 * length - 1)[
        :, :, :, :length
    ]


def banded_scores(query, table, left, right, length, heads, block=64):
    """The same scores from a band shifted per block of rows, plus one clipped value per row before and after it."""
    blocks = math.ceil(length / block)
    padded = blocks * block
    width = left + right + 1
    reach = block + width - 1
    qe = torch.matmul(F.pad(query, (0, 0, 0, padded - length)), table.t())  # column k is distance k - left
    # Row r of a block, key column c (key = start - left + c) holds qe[r, c - r] when 0 <= c - r < width.
    x = qe.reshape(heads * blocks, block, width)
    x = F.pad(x, (0, reach + 1 - width)).reshape(heads * blocks, block * (reach + 1))[:, : block * reach]
    x = x.reshape(heads * blocks, block, reach)
    offsets = torch.arange(reach)[None, :] - torch.arange(block)[:, None]
    x = x * ((offsets >= 0) & (offsets < width)).to(query.dtype)
    # Place block j at key offset j * block (keys shifted by +left) with a second shift over blocks.
    span = padded + left + right
    stride = span + block
    y = x.reshape(heads, blocks, block, reach).permute(0, 2, 1, 3).reshape(heads * block, blocks, reach)
    y = F.pad(y, (0, stride - reach)).reshape(heads * block, blocks * stride)[:, : blocks * span]
    near = y.reshape(heads, block, blocks, span).permute(0, 2, 1, 3).reshape(1, heads, padded, span)
    near = near[:, :, :length, left:left + length]
    distance = torch.arange(length)[None, :] - torch.arange(length)[:, None]
    before = (distance < -left).to(query.dtype)
    after = (distance > right).to(query.dtype)
    return near + qe[:, :, :length, :1] * before + qe[:, :, :length, -1:] * after


def patch_attention(scores_fn):
    """Replaces the relative_key attention forward; `scores_fn` None restores the original einsum."""

    def forward(self, hidden_states, attention_mask=None, relative_position_embeddings=None, output_attentions=False):
        length = FRAMES
        query = self.linear_q(hidden_states).view(1, length, self.num_heads, self.head_size).transpose(1, 2)
        key = self.linear_k(hidden_states).view(1, length, self.num_heads, self.head_size).transpose(1, 2)
        value = self.linear_v(hidden_states).view(1, length, self.num_heads, self.head_size).transpose(1, 2)
        scores = torch.matmul(query, key.transpose(-2, -1)) / math.sqrt(self.head_size)
        table = self.distance_embedding.weight.to(dtype=query.dtype)
        left, right = self.left_max_position_embeddings, self.right_max_position_embeddings
        if scores_fn is None:
            pos = torch.arange(length)
            distance = (pos[None, :] - pos[:, None]).clamp(-left, right)
            rel = torch.einsum("bhld,lrd->bhlr", query, table[distance + left])
        else:
            rel = scores_fn(query, table, left, right, length, self.num_heads)
        scores = scores + rel / math.sqrt(self.head_size)
        if attention_mask is not None:
            scores = scores + attention_mask
        probs = torch.softmax(scores, dim=-1)
        out = torch.matmul(probs, value).transpose(1, 2).reshape(1, length, self.num_heads * self.head_size)
        return self.linear_out(out), probs

    w2vbert.Wav2Vec2BertSelfAttention.forward = forward


class FrontEnd(torch.nn.Module):
    """SeamlessM4T filterbank: Povey window, pre-emphasis, 80 log-mel bins, per-bin normalization, frame pairs."""

    def __init__(self, mel_filters):
        super().__init__()
        n = torch.arange(FRAME, dtype=torch.float64)
        povey = (0.5 - 0.5 * torch.cos(2 * math.pi * n / (FRAME - 1))) ** 0.85
        k = torch.arange(NFFT // 2 + 1, dtype=torch.float64)
        angle = 2 * math.pi * n[:, None] * k[None, :] / NFFT
        self.register_buffer("cos", (povey[:, None] * torch.cos(angle)).float())
        self.register_buffer("sin", (povey[:, None] * torch.sin(angle)).float())
        self.register_buffer("mel", torch.from_numpy(np.asarray(mel_filters, dtype=np.float32)))
        self.count = (WINDOW_SAMPLES - FRAME) // HOP + 1
        self.register_buffer("index", (torch.arange(self.count)[:, None] * HOP + torch.arange(FRAME)[None, :]).reshape(-1))

    def forward(self, audio):
        frames = torch.index_select(audio[0], 0, self.index).reshape(self.count, FRAME)
        frames = frames - frames.mean(dim=1, keepdim=True)
        frames = frames - 0.97 * torch.cat([frames[:, :1], frames[:, :-1]], dim=1)
        power = (frames @ self.cos) ** 2 + (frames @ self.sin) ** 2
        logmel = torch.log(torch.clamp(power @ self.mel, min=1.192092955078125e-07))
        mean = logmel.mean(dim=0, keepdim=True)
        var = ((logmel - mean) ** 2).sum(dim=0, keepdim=True) / (self.count - 1)
        normed = (logmel - mean) / torch.sqrt(var + 1e-7)
        return normed[: FRAMES * 2].reshape(1, FRAMES, 160)


class Encoder(torch.nn.Module):
    def __init__(self, model):
        super().__init__()
        self.model = model

    def forward(self, features):
        return torch.log_softmax(self.model(input_features=features).logits, dim=-1)


def check(model, features):
    """Both attention forms must reproduce the original scores exactly."""
    with torch.inference_mode():
        patch_attention(None)
        reference = model(input_features=features).logits
        for name, fn in (("GPU", shifted_scores), ("NeuralEngine", banded_scores)):
            patch_attention(fn)
            diff = (model(input_features=features).logits - reference).abs().max().item()
            print(f"{name} attention: max |logit diff| {diff}")
            assert diff < 1e-3, name


def main(out_dir, run_check):
    model = Wav2Vec2BertForCTC.from_pretrained(MODEL, attn_implementation="eager").eval()
    processor = Wav2Vec2BertProcessor.from_pretrained(MODEL)
    front = FrontEnd(processor.feature_extractor.mel_filters).eval()
    with torch.inference_mode():
        features = front(torch.randn(1, WINDOW_SAMPLES) * 0.1)
        front_traced = torch.jit.trace(front, torch.zeros(1, WINDOW_SAMPLES))
    if run_check:
        check(model, features)
    front_ml = ct.convert(
        front_traced,
        inputs=[ct.TensorType(name="audio", shape=(1, WINDOW_SAMPLES))],
        outputs=[ct.TensorType(name="features")],
        minimum_deployment_target=ct.target.macOS14,
        compute_precision=ct.precision.FLOAT32,
    )
    vocab = processor.tokenizer.get_vocab()
    for name, fn in (("NeuralEngine", banded_scores), ("GPU", shifted_scores)):
        patch_attention(fn)
        with torch.inference_mode():
            encoder_traced = torch.jit.trace(Encoder(model).eval(), features)
        encoder_ml = ct.convert(
            encoder_traced,
            inputs=[ct.TensorType(name="features", shape=tuple(features.shape), dtype=np.float32)],
            outputs=[ct.TensorType(name="logprobs", dtype=np.float32)],
            minimum_deployment_target=ct.target.macOS14,
            compute_precision=ct.precision.FLOAT16,
        )
        config = cto.coreml.OptimizationConfig(global_config=cto.coreml.OpLinearQuantizerConfig(mode="linear_symmetric"))
        encoder_ml = cto.coreml.linear_quantize_weights(encoder_ml, config)
        pipeline = ct.utils.make_pipeline(front_ml, encoder_ml)
        pipeline.user_defined_metadata.update(SETTINGS)
        pipeline.user_defined_metadata["bartune.vocab"] = json.dumps(vocab, sort_keys=True)
        pipeline.short_description = (
            f"BarTune Music Aligner ({name}): {MODEL} by mrfakename (MIT), fine-tuned from facebook/w2v-bert-2.0 (MIT)"
        )
        pipeline.save(f"{out_dir}/LyricsAligner-{name}.mlpackage")
        print("saved", name)


if __name__ == "__main__":
    main(sys.argv[1], "--check" in sys.argv[2:])

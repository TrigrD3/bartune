# Model conversion scripts

These scripts build the Core ML models BarTune downloads. Each needs its own Python environment.

## `convert-music-lyrics-aligner.py`

Builds BarTune Music Aligner: LyricsAligner-NeuralEngine.mlpackage and LyricsAligner-GPU.mlpackage.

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
Both match the original attention exactly (checked with `--check`).

```bash
python3.12 -m venv .venv && .venv/bin/pip install torch==2.7.0 transformers==4.57.6 coremltools==9.0
.venv/bin/python scripts/convert-music-lyrics-aligner.py <out-dir> [--check]
```

Zip each package (`ditto -c -k --keepParent`), publish both as the `lyrics-aligner-model-N` pre-release and update `AlignerModelVariant.downloadSHA256` and `downloadSizeDescription`.

## `convert-lyrics-aligner.py`

Builds LyricsAligner.mlpackage, the Core ML model the Lyrics Alignment sync engine loads.

Converts the MMS forced-aligner (MahmoudAshraf/mms-300m-1130-forced-aligner, CTC over 31 romanized
letters) for a fixed 24 s window of 16 kHz mono audio, with 8-bit weights (about 300 MB).
The caller normalizes each window to zero mean and unit variance; doing it in the model overflows fp16.

```bash
python3 -m venv .venv && .venv/bin/pip install torch transformers coremltools
.venv/bin/python scripts/convert-lyrics-aligner.py <out-dir>
```

Tested with torch 2.15, transformers 5.24 and coremltools 9.0. Publish the zipped package as the `lyrics-aligner-model-N` pre-release and update `LyricsAlignerModel.downloadSHA256`.

## `convert-vocal-separator.py`

Builds the 8-bit vocals-only Open-Unmix UMX-HQ Core ML package for macOS 14 and later.

Input and output are stereo magnitude spectra. BarTune handles STFT, overlap, and iSTFT.

```bash
python3 -m venv .venv && .venv/bin/pip install openunmix==1.3.0 torch==2.7.0 coremltools==9.0 numpy==2.3.5
.venv/bin/python scripts/convert-vocal-separator.py <out-dir>
```

Tested with openunmix 1.3.0, torch/torchaudio 2.7.0 and coremltools 9.0. Zip the package with its top-level directory and the upstream MIT license. Pin the archive SHA-256 in VocalSeparatorModel.

`test_convert_vocal_separator.py` needs the vocal separator converter's dependencies: `python -m unittest discover -s scripts`.

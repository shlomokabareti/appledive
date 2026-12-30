# CoreAI (.aimodel) experiment — state & reproduction

Date: 2026-12-30. Repo clone: `/tmp/coreai-models` (github.com/apple/coreai-models,
shallow). If /tmp was cleaned, re-clone and `uv sync` at repo root.

## What works today

- **Export needs no Xcode** — pure Python (`coreai-torch` torch→CoreAI MLIR).
  `uv run coreai.vlm.export qwen3-vl --output-dir exports --overwrite`
  produced `exports/qwen3_vl_2b/` (5GB: main/embed/vision `.aimodel` + tokenizer).
- **Runtime needs Xcode 27** — installed via `mas install 497799835`,
  license accepted 2026-12-30. Build: `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build --product llm-server` (~26s).
- **Server**: `.build/debug/llm-server --model exports/qwen3_vl_2b --port 8080 --server-model-name qwen3_vl_2b`
  OpenAI-compatible `/v1/chat/completions` with `image_url` support. Asset compile ~60s on first load.

## Benchmark (TextEdit, 15 targets, 1600px scale)

| engine | hits | median latency | notes |
|---|---|---|---|
| coreai qwen3_vl_2b | 1/15 (7%) | 0.56s | ~1500 t/s prefill, ~55 t/s gen |
| lfmc LFM3-VL-2B-CU (llama.cpp :8766) | 11/15 (73%) | 3.92s | GGUF Q4_K_M |

Reproduce: `python3 benchmarks/ground.py --app TextEdit --targets 15 --scales 1600 --engine coreai,lfmc`
(`coreai` engine added in cc9ae25; needs llm-server on :8080, llama-server on :8766.)

## Key facts

- macOS `.aimodel` exports run on **GPU, not ANE** — `models/macos/` vs `models/ios/`
  split in coreai_models; iOS is the Neural Engine path. No macOS export touches ANE.
- Qwen3-VL-2B is a weak grounder on every runtime (7% CoreAI, ~17% MLX).
- CoreAI compiled inference is ~7x faster per call than llama.cpp for same-size models.

## LFM3-VL-2B-ComputerUse port scope (the open task)

Goal: `lfm3_vl` model_type → `.aimodel` bundle, macOS-only first.

HF source (cached): `~/.cache/huggingface/hub/models--Uddipan242--LFM3-VL-2B-ComputerUse`
Custom arch files in snapshot: `modeling_lfm3.py` (text, ~880 lines),
`modeling_lfm3_vl.py` (VL wrapper + vision tower, ~965), `lfm3_conv.py`.

Text decoder (`config.text_config`): 24 layers, `layer_types` =
conv/full_attention/sliding_attention mix; hidden 2048, 16 q heads / 4 kv,
head_dim 128, vocab 128000 (tied embeddings), intermediate 7680,
`conv_L_cache`=7 depthwise causal conv, `use_sandwich_norm`.
Attention: full → RoPE theta 1e6 partial_rotary 0.5; sliding → theta 1e4,
window 256.

`Lfm3ShortConv` (modeling_lfm3.py:332): in_proj → 3*hidden split (B,C,x),
gate `B*x`, depthwise causal conv1d k=7 (no bias), out `C*conv` → out_proj.

Closest template: `python/src/coreai_models/models/macos/qwen3_5.py`
(GDN short-conv + hybrid attention, 653 lines). Sliding-window ring cache:
`models/macos/muse_glimmer.py`. Model interface: `BaseForCausalLM` —
`export_state_names`, `kv_cache_layer_count`, `create_kv_cache_tensors`,
`new_eager_state`, `build_reference_inputs`, `build_dynamic_shapes`,
`_mutate_state_dict`, `load_state_dict`.

Still needed: `models/macos/lfm3.py` (+ ios variant later), registry entry in
`models/registry.py`, weight remap, `models/macos/lfm3_vl_vision.py` +
`vlm/export.py` wiring for `Lfm3VlForConditionalGeneration`.

## SAM3

Blocked: `facebook/sam3` gated — needs HF token + license acceptance.
Export recipe exists at `models/sam3/export.py` (iOS-targeted).

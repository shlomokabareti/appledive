# CoreAI (.aimodel) experiment — state & reproduction

Date: 2026-12-30. Repo clone: `~/Projects/coreai-models` (github.com/apple/coreai-models,
shallow), branch `lfm3-vl-port` holds the LFM3 port (commit e052430).
.venv editable path was re-pointed after the move; `swift build` may need a
rebuild if `.build` paths are stale.

## What works today

- **Export needs no Xcode** — pure Python (`coreai-torch` torch→CoreAI MLIR).
- **Runtime needs Xcode 27** — installed via `mas install 497799835`,
  license accepted 2026-12-30. Build: `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build --product llm-server`.
- **Server**: `.build/out/Products/Debug/llm-server --model <bundle> --port 8082 --server-model-name <name>`
  OpenAI-compatible `/v1/chat/completions` with `image_url` support. Asset compile ~4min on first load.

## LFM3-VL-2B-ComputerUse → .aimodel — DONE, validated

Bundle: `~/.local/share/appledive/models/lfm3-vlm-windowed/lfm3_vl_2b_computeruse`
Export: `cd ~/Projects/coreai-models && .venv/bin/python -m coreai_models.vlm.export lfm3-vl --output-dir <dir>`
Serve: `llm-server --model <bundle> --port 8082 --server-model-name lfm3_vl_coreai`

### Grounding benchmark — TextEdit, 10 targets, edge-padded 1024² input

| engine | runtime | hits | median latency | precision |
|---|---|---|---|---|
| **lfmcoreai** (this port) | CoreAI .aimodel f16 | **7/10 (70%)** | **3.98s** | dist_med 16.1pt |
| lfmc LFM3-VL-2B-CU | llama.cpp Q4_K_M | 7/10 (70%) | 3.36s | dist_med 16.6pt |
| coreai qwen3_vl_2b | CoreAI .aimodel | 1/15 (7%) | 0.56s | — |

**Parity with llama.cpp on identical weights.** ~1041 prompt tokens,
~100-400 completion tokens, finish=stop (no rambling).

Reproduce: `python3 benchmarks/ground.py --app TextEdit --engine lfmcoreai --targets 10 --scales 0 --coreai-url http://127.0.0.1:8082 --coreai-model lfm3_vl_coreai`

### Port architecture (all in `lfm3-vl-port` branch)

- `models/macos/lfm3.py` (~975 lines): hybrid decoder — Lfm3ShortConv
  (7-tap gated depthwise conv + convStates), full_attention (growing KV,
  partial RoPE θ=1e6), sliding_attention (θ=1e4, window 256), sandwich
  RMSNorm, per-head sigmoid gate. Vision path takes `inputs_embeds`.
- `models/macos/lfm3_vl_vision.py`: hybrid conv+attn ViT + fused
  projector → `vision.aimodel` (pixel_values→image_features f16).
- `vlm/lfm3_vl.py`: custom export pipeline (decoder + embed + vision +
  tokenizer + metadata.json, `image_strategy: pad`).

### The sliding-window problem — solved without Swift changes

CoreAI's VLM engine rejects ring caches (`CoreAISequentialEngine.swift:246`
TODO). Three variants were built and A/B-tested by greedy-decoding the same
prompt in eager torch:

| variant | reasoning quality | verdict |
|---|---|---|
| ring (sliding_kv_cache) | coherent | faithful, but Swift VLM refuses it |
| **WindowedSliding** (masked growing KV) | **coherent, ≈identical to ring** | **SHIPPED** |
| NoSliding (full attention) | semantic loops | rejected |

WindowedSliding: sliding layers keep own RoPE + `SDPA(is_causal=False)` but
route K/V through `keyCache`/`valueCache` under `_growing_window_mask`
(`(k_pos <= q_pos) & (q_pos - k_pos) < 256`). Ring is only a memory
optimization of the same windowed attention — semantics identical, state
ring-free. Config flag `sliding_window_masked=True`; 3-state export
(keyCache/valueCache/convStates).

Real ring support in the Swift VLM engine remains future work (would save
KV memory at long context; at max_ctx=4096 the growing cache costs ~90MB).

### Serving gotchas found

- **Image preprocessing**: server resizes to 1024². `stretch` distorted
  (30% hit); client-side `benchmarks/edgepad.py` aspect-fit + edge-replicate
  pad → square → server resize is identity (60%→70% after coord fix).
- **Greedy rambling is model-inherent**, not a port bug: llama.cpp loops on
  some prompts too; `generation_config.json` recipe is temp=0.1/top_k=50/
  rep_penalty=1.1 (llm-server lacks rep_penalty). Windowed fix restored
  normal stop behavior anyway.
- `reasoning_effort="none"` → degenerate tool calls; thinking is load-bearing.
- llm-server memory guard: refuses requests past ~17.5GiB Metal — kill idle
  llm-server instances if 503s appear.

## Qwen3-VL-2B (earlier benchmark, 15 targets @1600px)

coreai 1/15 (7%) @0.56s vs lfmc 11/15 (73%) @3.92s — Qwen3-VL weights are
the bottleneck on every runtime; CoreAI runtime ~7x faster per call than
llama.cpp for same-size models.

## SAM3

Blocked: `facebook/sam3` gated — needs HF token + license acceptance.
Export recipe exists at `models/sam3/export.py` (iOS-targeted).

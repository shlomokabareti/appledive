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

Two bundle variants (same weights, same export command):

- **ring (faithful, current)**: `~/.local/share/appledive/models/lfm3-vlm-ring/lfm3_vl_2b_computeruse`
  — 5-state contract: growing keyCache/valueCache + 256-slot
  slidingKeyCache/slidingValueCache ring + convStates. Requires the
  ring-aware multimodal prefill in CoreAISequentialEngine (commit
  82f7e89 on `lfm3-vl-port`).
- **windowed (fallback)**: `~/.local/share/appledive/models/lfm3-vlm-windowed/lfm3_vl_2b_computeruse`
  — 3-state contract; sliding layers use an explicit window mask over
  the growing KV cache instead of a ring. Semantically identical,
  slightly more KV memory. Works on any llm-server build.

Export: `cd ~/Projects/coreai-models && .venv/bin/python -m coreai_models.vlm.export lfm3-vl --output-dir <dir>`
Serve: `~/Projects/coreai-models/.build/out/Products/Debug/llm-server --model <bundle> --port 8082 --server-model-name lfm3_vl_ring`

### Grounding benchmark — TextEdit, 15 targets, both scales

| engine | runtime | 1600px hits | native hits | total | lat_med |
|---|---|---|---|---|---|
| lfmcoreai **4bit + int4 vision + Release** | CoreAI .aimodel int4 | 13/15 (87%) | 12/15 (80%) | **25/30** | **~1.9–2.3s** |
| lfmcoreai **4bit + Release** | CoreAI .aimodel int4 | 11/15 (73%) | 11/15 (73%) | 22/30 | ~1.8–2.1s |
| lfmcoreai 4bit Debug | CoreAI .aimodel int4 | 11/15 (73%) | 11/15 (73%) | 22/30 | ~2.0–2.8s |
| lfmcoreai **ring** | CoreAI .aimodel f16 | 11/15 (73%) | 10/15 (67%) | 21/30 | ~3.5s |
| lfmcoreai windowed | CoreAI .aimodel f16 | **13/15 (87%)** | 11/15 (73%) | **24/30** | ~3.7s |
| lfmc LFM3-VL-2B-CU | llama.cpp Q4_K_M | 11/15 (73%) | 12/15 (80%) | 23/30 | ~3.0s |
| coreai qwen3_vl_2b | CoreAI .aimodel | 1/15 (7%) | — | — | 0.56s |

**4-bit is the recommended config**: `--compression 4bit` at export
(coreai-opt int4 per-block weight-only on the text decoder) plus
`--vision-compression 4bit` for the vision tower (commit 7400e1f).
Decoder 3.2GB → 928MB, vision 725MB → 115MB (~1.15GB total vs ~4GB f16);
latency ~35–40% better than f16; Release `llm-server`
(`swift build -c release`) adds ~5%.

**int4 vision holds up**: 25/30 — the best variant measured. Fixed the
f16-vision run's `bold`/`line spacing`/`Full Screen` misses; `style` and
`Close` remain the model's hard targets. Controlled timing (max_tokens=8,
same screenshot) shows f16 vs int4 vision at identical ~0.59s — the
workload is decode-bound, so vision quantization's win is the ~600MB
footprint, not speed.

Bundles: `~/.local/share/appledive/models/lfm3-vlm-4bit-vq/lfm3_vl_2b_computeruse`
(int4 decoder + int4 vision — recommended), `lfm3-vlm-4bit/` (int4 decoder,
f16 vision). Serve the vq bundle on :8085 with the Release binary.

Ring vs windowed: per-target distances are **identical on ~10/15
targets** (bold 20.8, italic 19.4, strikethrough 14.9, …) — the math is
the same; the 3-target delta is bf16 noise flipping borderline calls
(e.g. `align center` misses catastrophically on one scale in *both*
variants, just different scales). Both sit at parity with llama.cpp.

`repetition_penalty` / `repetition_penalty_window` are now accepted by
llm-server (commit e257063); `repetition_penalty_window` without a
penalty is a 400.

Earlier 10-target run (scales=0 only): lfmcoreai 7/10 vs lfmc 7/10.

Reproduce: `python3 benchmarks/ground.py --app TextEdit --engine lfmcoreai --targets 15 --scales 1600,0 --coreai-url http://127.0.0.1:8082 --coreai-model lfm3_vl_coreai`

### Numerical parity vs HF (eager torch, bf16)

| check | result |
|---|---|
| vision tower, S=48 | max\|diff\| 1.1e-4, cosine ≈ 1.0 |
| text decoder, S=48 | cosine 0.99998 |
| text decoder, **S=600 > window** | cosine 0.99986, max\|diff\| 0.25 — uniform bf16 noise, no boundary-concentrated error |
| window mask semantics | analytically identical to HF `sliding_window_overlay` (`kv > q−256` ⟺ `q−k < 256`) |

### Adversarial battery (4bit+int4-vision bundle, :8085)

~50 hostile requests, zero crashes/hangs/wrong-image results:

- **Context**: 4087-token image prompt OK; +9 tokens → clean 400;
  decode-to-limit stops exactly at 4096 total; 3913-token text prompt OK.
- **Images**: 8×8, 4000×3000, 6000×200 panorama, noise, stripes, black —
  all 200; truncated PNG degrades gracefully; garbage bytes → clean 400;
  corrupt base64 / http URL / wrong shape → clean 400s.
- **Correctness**: red vs blue solid images interleaved → model sees the
  right color each time (int4 vision features are sane even on noise —
  "television static", not gibberish); deterministic at temp=0; two
  images in one message both encoded (~2×1024 tokens) and perceived.
- **Load**: 10 concurrent mixed image requests all 200 (~13s wall);
  prefix cache shares correctly across identical-image requests.
- **API strictness** (fixed in `466d93e` on `lfm3-vl-port`, patch 0007):
  the battery found `messages: []`, malformed content parts and `n>1`
  were silently accepted — all now clean 400s. Remaining nit: the
  thinking trace can consume the whole `max_tokens` budget leaving
  `content` empty (`reasoning_content` carries the trace — give it
  headroom, or `reasoning_effort:"none"` to skip thinking entirely).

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

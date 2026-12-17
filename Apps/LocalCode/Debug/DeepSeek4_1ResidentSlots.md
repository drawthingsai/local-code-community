# DeepSeek 4.1 Flash resident-slot allocations

`LLMZoo.Specification.minor` selects the allocation and full-residency estimate for
`DeepSeek4_1TextGenerator`. Both quantizations of 1214 use the 1214 tables. Older releases and
checkpoints without a catalog minor retain the 1017 tables. The measurements below cover i2x
only. The 3-bit checkpoints still use 2-bit estimates and can exceed the listed budgets.

Minimal and 8 GiB share the 16 GiB pools. Disabled keeps all 384 experts in each of 40 layers.
For pruned checkpoints, the loader caps each layer's slots at its remaining expert count.

## 1214 i2x

Fitted on 2026-12-17 for `deepseek_4.1_flash_1214_i2x.ckpt`, with the rowwise INT8 LM head
(173,229,285,376 bytes, SHA-256 `d19834f3320aff8e0feaf1001a0698b3bccd98f80eb2f2c04d89f9f5ca19bfb6`).
The loader maps a 9,153,200,128-byte prefix. Inline text tensors add 1,877,440 bytes.
The gate, up and down weights including scales take 9.35–13.57 MiB per expert depending
on the layer. Each pool buffer is charged in 16 KiB pages. No layer is fully resident.
These are weight budgets. KV caches, activations, staging and the optional drafter are extra.

The arrows compare the 1017 allocation with the refit on **the same 1214 routes and sizes**.
MiB/token estimates logical expert reads. Actual SSD traffic and token throughput depend
on the runtime and file cache.

| Tier GiB | Slots | Weight GiB | Fit hit | Category holdout | Decode hit | Decode MiB/token | SFT hit |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 16 | 760 | 15.983 | 56.11% | 56.03% | 56.41% → 57.97% | 1052.4 → 1017.4 | 52.46% → 54.07% |
| 24 | 1,580 | 23.980 | 72.31% | 72.25% | 71.46% → 72.24% | 687.7 → 672.7 | 67.99% → 68.79% |
| 32 | 2,400 | 31.998 | 81.24% | 81.15% | 80.14% → 80.59% | 478.1 → 470.5 | 77.36% → 77.76% |
| 40 | 3,212 | 39.967 | 86.79% | 86.69% | 85.68% → 85.94% | 344.6 → 340.9 | 83.48% → 83.67% |
| 48 | 4,028 | 47.967 | 90.46% | 90.37% | 89.43% → 89.68% | 254.8 → 250.5 | 87.60% → 87.80% |
| 56 | 4,844 | 55.976 | 92.96% | 92.88% | 92.17% → 92.34% | 188.7 → 186.1 | 90.63% → 90.77% |
| 64 | 5,656 | 63.973 | 94.74% | 94.67% | 94.19% → 94.29% | 140.4 → 138.9 | 92.89% → 92.99% |
| 72 | 6,472 | 71.977 | 96.06% | 96.00% | 95.66% → 95.75% | 104.7 → 103.5 | 94.59% → 94.69% |

The fit used the 2,345 think-mode records from the V4.1 imatrix corpus described below.
After filtering, 1,005,217 tokens remained. Each pool warmed up on the first 1,000 tokens.
The calibration replay tested pools from 8 to 380 slots in steps of four. Each step added
slots to the layer with the most misses saved per byte that fit within the tier.

The separate decode replay used 40,327 generated tokens from 48 prompts without DSpark.
The SFT validation replay scored 17,866 assistant tokens from 35 conversations after warmup.
At 16 GiB, refitting under the previous byte ceiling raised decode hits from 56.41% to
56.47%. Using another 564 MiB within the tier raised the hit rate to 57.97%.

## 1017 i2x

Fitted on 2026-11-07 for `deepseek_4.1_flash_1017_i2x.ckpt` (built as
`deepseek_4.1_flash_1017_i2xxs_w2q2k_sweep172gb_lgain_ds4_trailer.ckpt`, 172,970,156,032 bytes).
The previous tables were fitted for the 0910 checkpoint.

### Budget

The checkpoint stores every text weight but the routed banks first, embedding first, and the
loader maps and pins (mlocks) that prefix whole: 9,809,818,048 bytes (9.14 GiB). The routed banks
follow in layer order. A routed expert (gate, up, down and scales) takes 9.35 MiB in most layers
and 10.58, 11.11 or 12.34 MiB in the layers with larger formats, so the budget is bytes. A
tier's pool is the tier minus 9.14 GiB; 8 GiB shares the 16 GiB pool, as before.

| Tier | Pool | Slots | Calibration hit | Held-out category | Uniform pools | Decode hit | Decode reads per token |
|---|---:|---:|---:|---:|---:|---:|---:|
| 16 GiB | 6.86 GiB | 700 | 51.6% | 51.6% | 50.9% | 55.2% | 1,079 MiB |
| 24 GiB | 14.86 GiB | 1,520 | 68.6% | 68.6% | 67.9% | 70.0% | 722 MiB |
| 32 GiB | 22.86 GiB | 2,344 | 78.3% | 78.2% | 77.7% | 78.8% | 513 MiB |
| 40 GiB | 30.86 GiB | 3,164 | 84.5% | 84.4% | 83.8% | 84.5% | 374 MiB |
| 48 GiB | 38.86 GiB | 3,980 | 88.7% | 88.6% | 88.0% | 88.4% | 279 MiB |
| 56 GiB | 46.86 GiB | 4,800 | 91.6% | 91.5% | 91.0% | 91.4% | 208 MiB |
| 64 GiB | 54.86 GiB | 5,624 | 93.7% | 93.6% | 93.2% | 93.6% | 156 MiB |
| 72 GiB | 62.86 GiB | 6,436 | 95.2% | 95.2% | 94.8% | 95.2% | 117 MiB |

No tier keeps a layer fully resident. A full layer would also pin every layer stored before it,
since the loader maps the file up to the last tensor it loads whole.

The previous tables assumed 9.35 MiB for every expert. Priced with this checkpoint's sizes they
take more than their tier at every size, which is where their slightly higher hit rates come from:

| Tier | Previous pool | Previous calibration hit | Previous decode hit | New pool | New decode hit |
|---|---:|---:|---:|---:|---:|
| 16 GiB | 7.40 GiB | 53.1% | 56.4% | 6.86 GiB | 55.2% |
| 24 GiB | 15.94 GiB | 70.1% | 71.4% | 14.86 GiB | 70.0% |
| 32 GiB | 24.44 GiB | 79.5% | 80.0% | 22.86 GiB | 78.8% |
| 40 GiB | 33.01 GiB | 85.5% | 85.7% | 30.86 GiB | 84.5% |
| 48 GiB | 41.54 GiB | 89.5% | 89.6% | 38.86 GiB | 88.4% |
| 56 GiB | 50.11 GiB | 92.3% | 92.4% | 46.86 GiB | 91.4% |
| 64 GiB | 58.62 GiB | 94.3% | 94.3% | 54.86 GiB | 93.6% |
| 72 GiB | 66.56 GiB | 94.8% | 94.9% | 62.86 GiB | 95.2% |

### Method

As for GLM-5.3 (`GLM5_3ResidentSlots.md`). The corpus is ds4's imatrix calibration set rendered
for V4.1 (`gguf-tools/imatrix/dataset/rendered_prompts_deepseek41_flash.txt`). Only the 2,345
think records were traced (each record also appears as nothink with the same text): 1.44M tokens,
prefilled from empty state through `DeepSeek4_1TextGenerator` with bounded replay off, so every
layer routes every token, with the routing outputs of `DeepSeek4_1CausalLM(outputRouting:)`.
System spans, mostly repeated tool schemas that are never decoded, are skipped: 911K tokens run
through one pool per layer in corpus order, the first 1,000 only warming it.

The simulator replays ccv's pool policy (`MoEWeightsStreamingKernel.cpp`) for pools of 8 to 380
experts in steps of 4, plus 384. Slots go, from the smallest pools, to the step that saves the
most misses per byte and still fits, so the larger experts get fewer slots where they save less.

A token shares 1.64 of its 6 experts with the previous one on the corpus and 1.92 in decoding,
against 0.09 by chance.

### Validation

- Leaving one category out, refitting on the others and scoring it changes the hit rate by at most
  0.1 points.
- Decode: the same 60 prompts as GLM-5.3, each sampled for up to 1,024 tokens with thinking at T=1
  and min-p 0.01 (40,891 tokens; the agent records end with a finished turn and decode nothing).
  The plans score within 0.25 points of plans refitted on the decode trace.

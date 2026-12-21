# DeepSeek 4.1 Flash resident-slot allocations

`LLMZoo.Specification.minor` selects the allocation and full-residency estimate for
`DeepSeek4_1TextGenerator`. Both quantizations of 1214 use the 1214 tables. Older releases and
checkpoints without a catalog minor retain the 1017 tables. The measurements below cover i2x
only. The 3-bit checkpoints still use 2-bit estimates and can exceed the listed budgets.

Minimal and 8 GiB share the 16 GiB pools. Disabled keeps all 384 experts in each of 40 layers.
For pruned checkpoints, the loader caps each layer's slots at its remaining expert count.

## 1214 i2x FTQ N48

Fitted on 2026-12-21 for `deepseek_4.1_flash_1214_ftq_n48_g28_31_mxfp4_9d_lgain_head_i8x_ds4_trailer.ckpt`
(170,364,559,360 bytes, SHA-256 `0045f57b10e564a83c215a49f341d96b5d3ba729c648afe20ddbf77d4bfaf2af`).
The loader maps a 9,153,200,128-byte prefix. Inline text tensors add 1,877,440 bytes.
A routed expert takes 9.35–14.19 MiB including its scales. Each of the 111 FTQ projections
adds one shared 1 KiB codebook. Nine down projections use MXFP4. Round each of the three
buffers per layer to 16 KiB after adding any codebook. KV, activations, staging and the
optional drafter are separate from the weights budget.

The arrows compare the December 17 allocation with the refit on the same FTQ N48
routes and sizes. MiB/token estimates logical reads of routed expert weights.
Physical SSD traffic and throughput depend on the runtime and file cache.

| Tier GiB | Slots | Weight GiB | Fit hit | Category holdout | Decode hit | Decode MiB/token | SFT hit |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 16 | 772 | 15.991 | 56.32% | 56.25% | 57.19% → 57.53% | 1012.7 → 1007.3 | 54.14% → 54.47% |
| 24 | 1,608 | 23.993 | 72.57% | 72.48% | 71.39% → 71.80% | 677.4 → 670.0 | 68.77% → 69.17% |
| 32 | 2,440 | 31.978 | 81.45% | 81.40% | 79.91% → 80.27% | 476.6 → 469.3 | 77.71% → 78.09% |
| 40 | 3,268 | 39.976 | 86.98% | 86.89% | 85.40% → 85.72% | 346.2 → 339.6 | 83.60% → 83.94% |
| 48 | 4,100 | 47.996 | 90.63% | 90.53% | 89.26% → 89.55% | 254.5 → 248.8 | 87.75% → 88.05% |
| 56 | 4,928 | 55.997 | 93.10% | 93.00% | 92.02% → 92.26% | 189.2 → 184.5 | 90.76% → 91.01% |
| 64 | 5,752 | 63.970 | 94.85% | 94.79% | 94.03% → 94.24% | 141.6 → 137.4 | 92.96% → 93.19% |
| 72 | 6,580 | 71.980 | 96.17% | 96.11% | 95.53% → 95.71% | 106.1 → 102.5 | 94.67% → 94.87% |

Calibration used the same 2,345 think-mode records and 1,440,275 input tokens as the
December 17 run. The simulator replayed 1,005,217 tokens after excluding
the preamble, system spans and role markers. Each trace used its first 1,000 eligible tokens
to warm the pools. With capacities from 8 through 380 in steps of four, each step prioritized
the most misses saved per additional byte that fit. For category holdout, we excluded each
category in turn from fitting and weighted the held-out hit rates by token count.

We replayed the same 60 stratified prompts as the previous fit. With seed 42, a 1,024-token
limit per prompt and DSpark off, 48 prompts produced 38,963 tokens. The other prompts ended
on completed turns. We scored 37,963 decode tokens after warmup. A separate SFT replay
used 35 conversations and scored 17,866 assistant tokens after warmup. User messages and tool
responses provided context only.

At 72 GiB, redistributing slots under the previous table's byte limit raised decode hits
from 95.53% to 95.57%. Using another 856.9 MiB within the tier raised the hit rate to 95.71%.

For local runs, `DeepSeek4_1Generate` looks up the catalog minor by filename. Pass a symlink
named `deepseek_4.1_flash_1214_i2x.ckpt` pointing to the FTQ file. Its long development
filename alone selects the 1017 fallback. On a deterministic smoke prompt, the previous
and fitted generators at 16 and 72 GiB and the fully resident control all produced
the same 64 token IDs.

The shared table is calibrated for this store. On the 72 GiB tier the previous 1214 i2x and
i3x layouts would use 73.31 and 89.30 GiB respectively, based on their saved tensor maps.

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

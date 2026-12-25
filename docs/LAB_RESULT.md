# Sharing one laptop GPU between a 60 fps app and a local LLM: what I measured

Measurements on one RTX 4070 Laptop GPU, Windows 11, driver 616.92. Not peer reviewed. Drafted with AI help (Claude Code) and checked against the logged data; see "How this was built" in the README.

## The question
A game or renderer needs the GPU every 16.7 ms. A local llama.cpp model wants it too. Can the model use the leftover time without making frames late?

## Result 1: pause the model between layer groups
llama.cpp runs a token as one CUDA graph, so a model can only start a token if a whole token fits in the gap. I split the token into 14 layer groups with a pause point between them. With a synthetic CUDA foreground at 60 fps and the clock locked at 1800 MHz, a 3B model decoded at 17.5 tok/s in 4 ms gaps, where whole-token gating gave 0. At 2 ms it gave 7.2 tok/s with 1.7 percentage points more late frames. Splitting costs 1.4% (8B) to 2.2% (3B) per token, and the output tokens are identical.

Stock llama.cpp can do the same through its `cb_eval` callback: 14 pauses per token, identical tokens, about 5.7% slower on a quick 3-run test (noisy, clock unlocked, not directly comparable to the patch figure).

This is not new as an idea. Layer-level preemption appears in ConServe and LEGO, among others. What I add is one measured setting.

## Result 2: which GPU work overlaps on Windows
Two separate Windows processes running the same spin kernel did not run at the same moment (12 of 12 runs, one session). Host-to-device copies ran alongside compute. Device-to-device copies took turns with it. With hardware GPU scheduling (HAGS) off, a device-to-host copy starved the compute process (it kept 19% of its GPU time). Overlap for copies and video is inferred from throughput. Linux studies report similar patterns; I did not find the Windows and HAGS comparison written up. Details: [ENGINE_CONCURRENCY_NOTE.md](ENGINE_CONCURRENCY_NOTE.md).

## What did not work
These come from local lab runs that are not in this repository, so they cannot be reproduced from it.

- One process with two streams did only 1.02x the work of running a memory-heavy and a compute-heavy job alone, against a needed 1.10x. Two separate programs got 0.76x.
- A broker that gives each program a fixed slice of the GPU protected a small job well, but a plain high-priority stream in one process did about as well on the pair tested, using the whole GPU.
- An early "1.65x for two chat models" figure mixed two setups. In one round the same-condition gain was about 1.2x, and plain streams did slightly better.

## Limits
One laptop, one driver, synthetic foreground, no real game, at most 2 sessions per result, no outside reproduction. I never compared against the free Process Lasso GPU-priority setting, which may do as well. I found nobody asking for this feature.

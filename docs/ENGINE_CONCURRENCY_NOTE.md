# Which GPU engines run at the same moment for two Windows processes? Measurements on one RTX 4070 Laptop GPU

Status: measurement note, not peer reviewed. All numbers are from one laptop. Drafted with AI help (Claude Code) and reviewed by the author; see "How this was built" in the README. Journal numbers (0077 to 0088) name lab journals that are kept locally and are not part of this repository (unpublished).

## Summary

On this laptop, two separate Windows processes that both ran the same spin kernel did not run at the same moment. The GPU switched between them, and together they got less work done than one process alone. This is shown for spin kernels only. A different pair (a memory-heavy kernel and a compute-heavy kernel) gave an overlap reading I could not trust, so it is unresolved and not part of this note. Other kinds of work behave differently. A host-to-device (H2D) copy in one process kept its solo throughput next to another process's compute, so the two must have overlapped. A device-to-host (D2H) copy did the same with Windows hardware-accelerated GPU scheduling (HAGS) on. With HAGS off, the D2H copy still ran at full speed (r_B 0.98), but the compute process kept only 19% of its GPU time (r_A 0.19), so this is really starvation of the compute process. Device-to-device (D2D) copies were time-sliced with compute. With HAGS on, video decode (NVDEC) and encode (NVENC) processes kept about 96-99% of their solo throughput, so they must have overlapped with compute, but they cost the compute process some of its GPU time. With HAGS off, that cost moved to the codec process: NVENC was time-sliced by the pre-registered rule (S 1.03, r_B 0.16) and NVDEC's throughput dropped (r_B 0.49). Only the compute + compute case was measured directly for overlap; the other cases are inferred from throughput ratios. These are results for one GPU, one driver and one machine. They may not hold elsewhere.

## Setup

- One laptop: RTX 4070 Laptop GPU (36 SMs), driver 616.92, Windows 11, WDDM driver model.
- Process A runs spin kernels on all 36 SMs. This is work for the 3d engine. It uses almost no memory bandwidth.
- Process B runs one other thing: a copy (H2D, D2H or D2D, 256 MiB buffers), an ffmpeg NVDEC decode or NVENC encode of 1080p video, a second spin process (compute), or a CPU-only ffmpeg decode (control, no GPU use).
- For each pair, B runs alone, A runs alone, then both run together. 3 reps, 8 s each, order shuffled.
- r_B is B's throughput together divided by B alone. r_A is A's GPU time received together divided by alone. S = r_A + r_B. S near 2 means two full GPUs of work; S near 1 or less means they took turns.
- Rules written before the data (lab journal 0079, unpublished): concurrent if r_A >= 0.90 and r_B >= 0.90; time-sliced if S <= 1.20; otherwise partial.
- Method check: compute + compute must come out time-sliced. It did in every run (S 0.69 to 0.80).
- In the tables A keeps 4 jobs queued on the GPU (lab journal 0083, unpublished), so a busy CPU does not slow A.
- HAGS on and HAGS off were measured in different sessions with a reboot between them (lab journals 0084, 0086, 0088, unpublished).

## Engine table

Sources: lab journal 0084 (HAGS on; compute, cpu, H2D, NVDEC, NVENC), lab journal 0088 (HAGS on; D2H, D2D), lab journal 0086 (HAGS off; all rows). The journals are unpublished. The table is generated from the `summary.json` files by `tools/engine_note_numbers.py`.

<!-- numbers:begin -->

| B (second process) | HAGS on: r_A | r_B | S | verdict | HAGS off: r_A | r_B | S | verdict |
|---|---|---|---|---|---|---|---|---|
| compute (second spin process, method check) | 0.42 | 0.37 | 0.80 | time-sliced | 0.27 | 0.42 | 0.69 | time-sliced |
| cpu-only control (ffmpeg software decode) | 1.00 | 0.89 | 1.89 | partial | 1.00 | 0.89 | 1.89 | partial |
| H2D copy | 1.00 | 1.01 | 2.01 | concurrent | 1.00 | 1.00 | 1.99 | concurrent |
| D2H copy | 1.00 | 0.99 | 1.99 | concurrent | 0.19 | 0.98 | 1.17 | time-sliced |
| D2D copy | 0.30 | 0.41 | 0.71 | time-sliced | 0.75 | 0.17 | 0.94 | time-sliced |
| NVDEC decode (ffmpeg) | 0.78 | 0.99 | 1.77 | partial | 0.91 | 0.49 | 1.40 | partial |
| NVENC encode (ffmpeg) | 0.68 | 0.96 | 1.64 | partial | 0.87 | 0.16 | 1.03 | time-sliced |

Medians of 3 reps. Run folders: HAGS on 20261117T150717Z (all rows except D2H and D2D) and 20261119T120321Z (D2H and D2D); HAGS off 20261119T113158Z.

<!-- numbers:end -->

## Findings

### D2H copies depend on HAGS (lab journals 0086, 0088, unpublished)

With HAGS on, a D2H copy and A's compute both kept about 99-100% of their solo throughput (S 1.99), so they must have overlapped. With HAGS off, the copy still ran at about full speed (r_B 0.98), but A kept only 19% of its GPU time (r_A 0.19, S 1.17). The label "time-sliced" for that row is not quite right. The copy was not slowed. A was starved. The S value of 1.17 is close to the 1.20 limit, so the label comes from the rule, not from a clear case of turn-taking. We did not find out why.

### NVDEC and NVENC cost the compute process; with HAGS off the cost moves (lab journals 0084, 0086, unpublished)

With HAGS on, the codec process kept 96-99% of its solo speed, so it must have overlapped with A, but A lost GPU time: A kept 78% next to NVDEC and 68% next to NVENC. A CPU-only control did not cost A anything (r_A 1.00), so this loss is not a host-side effect. With HAGS off the picture flips. A kept 91% next to NVDEC and 87% next to NVENC, but the codec process fell to 49% (NVDEC) and 16% (NVENC) of its solo speed. NVENC went from partial to time-sliced by the rule. We do not know the cause of the cost to A. A possible reason is that the codec path also submits small jobs to the 3d engine, but we did not test that.

### H2D copies kept full speed next to another process's compute (lab journals 0084, 0086, unpublished)

A H2D copy and A's compute each kept 100% of their solo throughput (S 2.01 with HAGS on, 1.99 off), so they must have overlapped. This is the only row that meets the "concurrent" rule in both HAGS settings. It needs A to keep work queued. In earlier runs where A waited on the host after every job, A seemed to lose 17% next to a copy, but a CPU-only process caused the same loss (lab journal 0082, unpublished), so that loss came from the host side of the probe.

### D2D copies are time-sliced with compute (lab journals 0080, 0086, 0088, unpublished)

A device-to-device copy behaves like 3d-engine work. Together with A, S was 0.71 with HAGS on and 0.94 with HAGS off. S differs by 0.23 between the two, with a different split of the loss (on: r_B 0.41, r_A 0.30; off: r_B 0.17, r_A 0.75). Both are time-sliced. The compute control S also moved between sessions (0.80, 0.76 and 0.69), so variation up to about 0.1 was seen between sessions (lab journal 0088, unpublished).

### Confirmation: two compute processes are time-sliced (lab journal 0077, unpublished)

Blocks from two CUDA processes were never on the GPU at the same moment: 0.0 ms of overlap in 3.5-4.2 s, in all four runs (this is the only direct overlap measurement in this note), including runs where each process used a different set of SMs through green contexts. Inside one process, green contexts did give two workloads disjoint SMs at the same time. The E1 method check repeats this with a different metric (S 0.69 to 0.80, lab journals 0080, 0084, 0086, 0088, unpublished). The overlap data and scripts for the 0.0 ms measurement (lab journal 0077) are not included in this repository, so that one claim cannot be reproduced from here.

### What the Windows GPU engine counters list (lab journal 0079, unpublished)

The adapter's engines as listed by the Windows GPU engine counters are `3d`, 6 copy engines, `videoencode`, `videodecode` and `ofa_0`, with no separate compute engine. This is from counters read on this machine and was not independently verified. The per-process counters were too coarse to use as evidence. The list fits with compute from two processes taking turns, but it does not prove why.

## How the method changed

The pre-registered metric for A was jobs per second. A pilot run (lab journal 0079, unpublished; data `20261117T140717Z`) showed that this metric cannot see time-slicing: a spin block ends 2 ms after it starts, even if the GPU swapped it out in the middle. The compute + compute control came out "concurrent" (S 1.86), which contradicts lab journal 0077. So the metric was replaced by GPU time received (blocks times 2 ms, minus the recorded time off the GPU, per second of wall time). The thresholds did not change. This is recorded as a deviation in lab journal 0079. Re-analysing the pilot with the final metric gives S 0.73 (pilot `summary.json`), versus 1.86 with the original metric, which shows why the metric was changed. The pilot is not used in any result. We also added a 2 s warm-up before each B-alone run. This is consistent with an idle GPU lowering the PCIe speed and making copies look faster next to A, but we did not establish that as the cause.

## Limits and what is not known

- One laptop, one GPU, one driver (616.92). Results may not hold on other GPUs, drivers or Windows builds.
- HAGS on and off are confounded with sessions and reboots. The runs were not interleaved. The HAGS-on rows come from two sessions (17 Nov and 19 Nov).
- The Windows build was not recorded for the HAGS-on runs of 17 Nov. The HAGS-off and the 19 Nov HAGS-on runs used build 26200.9711, and "no OS update found" between them. Both were recorded in the unpublished lab journals, not in `env.json` or the manifest. An OS difference is not excluded.
- For the 17 Nov HAGS-on runs, `env.json` has the HAGS registry value absent. "HAGS on" there rests on a dxdiag reading that is not stored in the data files (HAGS on is the default, and it was checked on 17 Nov).
- The ffmpeg version was not recorded. The GPU-side cost of NVDEC and NVENC is inferred partly from the CPU-only control, not measured directly.
- The D2H row with HAGS off is labeled "time-sliced" by the rule, but it is really starvation of A (r_B 0.98, r_A 0.19).
- E1b to E1e (lab journals 0081 to 0088, unpublished) were follow-ups chosen after seeing earlier results. Their pre-registrations were written seconds to under a minute before the data (E1b about 45 s; E1c, E1d and E1e a few seconds). These timings come from git commit times against run folder timestamps in the unpublished local history. The earlier S1 and S1b runs (lab journals 0077, 0078) were not pre-registered.
- The cause of the NVDEC and NVENC cost is not identified.
- A is a synthetic spin kernel with almost no memory traffic. This measures engine scheduling, not memory-bandwidth interference.
- Only 3 reps per cell.
- The concurrency verdicts for the non-compute rows come from throughput ratios, not from direct overlap measurements.
- The two HAGS-on data sets were taken in different sessions and power states (17 Nov E1c: on AC, power plan Balanced; 19 Nov E1e: on AC).
- The ffmpeg rows are end-to-end frames per second. The CPU-only control shows that ffmpeg's throughput is sensitive to host CPU load (r_B 0.89, per-rep 0.74 to 1.03).

## Prior work

NVIDIA's CUDA C Best Practices Guide says "contexts sharing the same GPU are time-sliced" ([link](https://docs.nvidia.com/cuda/cuda-c-best-practices-guide/index.html); the wording is from a search excerpt of the guide, and we did not read the surrounding section). Our shallow search did not surface per-engine measurements for this case, so this note adds measurements on Windows with WDDM for the engine pairs above. Our literature search was shallow. We do not claim these results are new, and other people may have measured the same things.

## Reproduce

The lab journals and the pre-registration history are kept locally and are not part of this repository. The published evidence is the `summary.json`, `env.json` and `manifest.jsonl` files and the scripts.

- Runner: `experiments/e1_engines/run_e1.ps1` (PowerShell, needs ffmpeg with NVENC/NVDEC, and a built `gc_probe` and `e1_copy`). It writes raw outputs and `manifest.jsonl`.
- Copy program: `experiments/e1_engines/e1_copy.cu`. Spin program: `experiments/s1_spatial/gc_probe.cu`.
- Analysis: `experiments/e1_engines/analyze_e1.py` writes `summary.json` per run folder.
- Data kept here: `data/e1_engines/<run folder>/` with `summary.json`, `env.json` and `manifest.jsonl` only. The raw per-run text files and counters are not included.
- Check the table: `python tools/engine_note_numbers.py --check docs/ENGINE_CONCURRENCY_NOTE.md`.
- Run folders: `20261117T150717Z` (HAGS on, lab journal 0084), `20261119T120321Z` (HAGS on, lab journal 0088), `20261119T113158Z` (HAGS off, lab journal 0086). Older folders: `20261117T141323Z` (lab journal 0080), `20261117T143515Z` (lab journal 0082), `20261117T140717Z` (pilot, lab journal 0079).

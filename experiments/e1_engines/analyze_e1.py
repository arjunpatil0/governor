"""E1 analysis (pre-registration: journal/0079). Usage: python analyze_e1.py <data/e1_engines/STAMP>

Reads manifest.jsonl and the raw stdout files written by run_e1.ps1; writes summary.json and prints a table.
r_B = B throughput together / B alone; r_A = A jobs/s while B ran / A jobs/s alone; S = r_A + r_B (same rep).
Verdict per pair from the medians over reps: concurrent if r_A >= 0.90 and r_B >= 0.90; time-sliced if S <= 1.20; else partial.
"""
import json
import statistics
import sys
from collections import defaultdict
from pathlib import Path

NVDEC_FRAMES = 1800 * 4          # in1080.mp4 has 1800 frames, played with -stream_loop 3
FFMPEG_START_S = 0.3             # skip ffmpeg start-up when choosing A's comparison window


def jobs(path):
    out = []
    for line in Path(path).read_text(encoding="utf-8", errors="replace").splitlines():
        line = line.strip()
        if line.startswith("{") and '"t0_ns"' in line:
            j = json.loads(line)
            out.append((j["t0_ns"], j["t1_ns"], j.get("gap_ms_sum", 0.0)))
    return out


def summary_line(path):
    for line in Path(path).read_text(encoding="utf-8", errors="replace").splitlines():
        if '"summary":true' in line:
            return json.loads(line)
    raise ValueError(f"no summary line in {path}")


# A spin block runs for a fixed span of GPU wall time even when it is swapped out, so jobs/s cannot see time-slicing.
# The metric is GPU time received: per job, blocks x spin minus the recorded off-GPU gaps, per second of wall time.
# gc_probe proc: blocks = 6 per SM x 36 SMs x 4 = 864, spin 2.0 ms (defaults; run_e1.ps1 passes neither).
BLOCK_MS = 864 * 2.0


def recv_ms(js):
    return sum(BLOCK_MS - j[2] for j in js)


def rate_alone(js):
    js = js[2:]                                  # drop warm-up jobs
    return recv_ms(js) / ((js[-1][1] - js[0][0]) / 1e9)


def rate_in(js, w0, w1):
    inside = [j for j in js if j[0] >= w0 and j[1] <= w1]
    gap = sum(j[2] for j in inside)
    return recv_ms(inside) / ((w1 - w0) / 1e9), gap


def b_throughput(pair, run, d, bsec):
    """Returns (throughput, window start ns, window end ns)."""
    f = d / run["b_file"]
    if pair in ("h2d", "d2h", "d2d", "h2d_noev"):
        s = summary_line(f)
        return s["gbps_total"], s["epoch_start_ns"], s["epoch_end_ns"]
    if pair == "compute":
        js = jobs(f)
        w0, w1 = js[0][0], js[-1][1]
        return recv_ms(js) / ((w1 - w0) / 1e9), w0, w1
    frames = int(1000 * bsec) if pair == "nvenc" else NVDEC_FRAMES
    secs = (run["b_end"] - run["b_start"]) / 1e9
    return frames / secs, run["b_start"] + int(FFMPEG_START_S * 1e9), run["b_end"]


def main(d):
    d = Path(d)
    env = json.loads(Path(d / "env.json").read_text(encoding="utf-8-sig"))
    bsec = float(env["b_seconds"])
    runs = [json.loads(l) for l in (d / "manifest.jsonl").read_text(encoding="utf-8-sig").splitlines() if l.strip()]
    by = defaultdict(dict)
    for r in runs:
        by[(r["pair"], r["rep"])][r["cond"]] = r
    rows = defaultdict(list)
    for (pair, rep), c in sorted(by.items()):
        b_alone, _, _ = b_throughput(pair, c["B_alone"], d, bsec)
        a_alone = rate_alone(jobs(d / c["A_alone"]["a_file"]))
        b_with, w0, w1 = b_throughput(pair, c["together"], d, bsec)
        a_with, a_gap_ms = rate_in(jobs(d / c["together"]["a_file"]), w0, w1)
        rb, ra = b_with / b_alone, a_with / a_alone
        rows[pair].append(dict(rep=rep, b_alone=b_alone, b_with=b_with, a_alone=a_alone, a_with=a_with,
                               r_A=ra, r_B=rb, S=ra + rb, a_gap_ms_in_window=a_gap_ms, window_s=(w1 - w0) / 1e9))
    result = {"env": env, "pairs": {}}
    print(f"{'pair':8} {'r_A':>6} {'r_B':>6} {'S':>6}  verdict       B alone -> with")
    for pair, rs in rows.items():
        ra = statistics.median(x["r_A"] for x in rs)
        rb = statistics.median(x["r_B"] for x in rs)
        s = statistics.median(x["S"] for x in rs)
        verdict = "concurrent" if ra >= 0.90 and rb >= 0.90 else "time-sliced" if s <= 1.20 else "partial"
        unit = "GB/s" if pair in ("h2d", "d2h", "d2d", "h2d_noev") else "block-ms/s" if pair == "compute" else "fps"
        ba = statistics.median(x["b_alone"] for x in rs); bw = statistics.median(x["b_with"] for x in rs)
        print(f"{pair:8} {ra:6.3f} {rb:6.3f} {s:6.3f}  {verdict:12}  {ba:.1f} -> {bw:.1f} {unit}")
        result["pairs"][pair] = dict(median_r_A=ra, median_r_B=rb, median_S=s, verdict=verdict, unit=unit, reps=rs)
    (d / "summary.json").write_text(json.dumps(result, indent=1), encoding="utf-8")


if __name__ == "__main__":
    main(sys.argv[1])

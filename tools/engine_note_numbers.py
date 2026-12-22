"""Regenerates the engine table of docs/ENGINE_CONCURRENCY_NOTE.md from data/e1_engines/*/summary.json.
   python tools/engine_note_numbers.py                           print the markdown block
   python tools/engine_note_numbers.py --check docs/ENGINE_CONCURRENCY_NOTE.md   exit 1 if the block between
                                                                 <!-- numbers:begin --> and <!-- numbers:end --> differs
HAGS on:  20261117T150717Z (compute, cpu, h2d, nvdec, nvenc; journal 0084) and 20261119T120321Z (d2h, d2d; journal 0088).
HAGS off: 20261119T113158Z (all seven rows; journal 0086). A = gc_probe procq (4 jobs queued) in all of them."""
import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
D = ROOT / "data/e1_engines"
BEGIN, END = "<!-- numbers:begin -->", "<!-- numbers:end -->"
ON_A, ON_B, OFF = "20261117T150717Z", "20261119T120321Z", "20261119T113158Z"
ROWS = [("compute", "compute (second spin process, method check)", ON_A), ("cpu", "cpu-only control (ffmpeg software decode)", ON_A),
        ("h2d", "H2D copy", ON_A), ("d2h", "D2H copy", ON_B), ("d2d", "D2D copy", ON_B),
        ("nvdec", "NVDEC decode (ffmpeg)", ON_A), ("nvenc", "NVENC encode (ffmpeg)", ON_A)]


def pairs(stamp):
    return json.loads((D / stamp / "summary.json").read_text(encoding="utf-8"))["pairs"]


def block():
    on = {s: pairs(s) for s in (ON_A, ON_B)}
    off = pairs(OFF)
    L = [BEGIN, "",
         "| B (second process) | HAGS on: r_A | r_B | S | verdict | HAGS off: r_A | r_B | S | verdict |",
         "|---|---|---|---|---|---|---|---|---|"]
    for key, name, src in ROWS:
        a, b = on[src][key], off[key]
        f = lambda x: f"{x['median_r_A']:.2f} | {x['median_r_B']:.2f} | {x['median_S']:.2f} | {x['verdict']}"
        L.append(f"| {name} | {f(a)} | {f(b)} |")
    L += ["", f"Medians of 3 reps. Run folders: HAGS on {ON_A} (all rows except D2H and D2D) and {ON_B} (D2H and D2D); HAGS off {OFF}.", "", END]
    return "\n".join(L)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--check", metavar="NOTE")
    a = ap.parse_args()
    text = block()
    if not a.check:
        print(text)
        return 0
    s = Path(a.check).read_text(encoding="utf-8").replace("\r\n", "\n")
    m = re.search(re.escape(BEGIN) + r".*?" + re.escape(END), s, re.S)
    if not m:
        print("no numbers block in", a.check)
        return 1
    if m.group(0) != text:
        print("numbers block differs from the data; regenerate with: python tools/engine_note_numbers.py")
        return 1
    print("engine table matches the data")
    return 0


if __name__ == "__main__":
    sys.exit(main())

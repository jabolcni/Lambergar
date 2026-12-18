#!/usr/bin/env python3
"""Interleaved A/B benchmark comparison.

Alternates between baseline and candidate binaries each round so both
experience the same CPU thermal/frequency state. Much fairer than running
all baseline runs then all candidate runs.

Usage:
    python3 ab_compare.py --baseline ./old_lambergar --candidate ./zig-out/bin/lambergar --rounds 6 --taskset 3
"""
import argparse
import math
import re
import statistics
import subprocess
import sys

LINE_RE = re.compile(r"^\s*(\d+)\s+nodes\s+(\d+)\s+nps\s*$")


def bench_once(engine: str, mode: str, depth: int | None, taskset: str | None) -> tuple[int, int]:
    cmd: list[str] = []
    if taskset:
        cmd.extend(["taskset", "-c", taskset])
    cmd.extend([engine, mode])
    if depth is not None:
        cmd.append(str(depth))
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=False)
    if proc.returncode != 0:
        sys.stderr.write(proc.stderr)
        raise RuntimeError(f"engine failed: {' '.join(cmd)}")
    for line in reversed(proc.stdout.splitlines()):
        m = LINE_RE.match(line.strip())
        if m:
            return int(m.group(1)), int(m.group(2))
    raise RuntimeError(f"could not parse output from {' '.join(cmd)}\nstdout:\n{proc.stdout}")


def ci95(values: list[float]) -> float:
    if len(values) < 2:
        return 0.0
    return 1.96 * statistics.stdev(values) / math.sqrt(len(values))


def main() -> int:
    p = argparse.ArgumentParser(description="Interleaved A/B benchmark comparison")
    p.add_argument("--baseline", required=True, help="Path to baseline engine binary")
    p.add_argument("--candidate", required=True, help="Path to candidate engine binary")
    p.add_argument("--rounds", type=int, default=6, help="Number of A/B round pairs (default 6 = 12 total runs)")
    p.add_argument("--warmup", type=int, default=1, help="Warmup pairs before measuring (default 1)")
    p.add_argument("--mode", default="bench", choices=["bench", "benchhce"], help="Bench mode")
    p.add_argument("--depth", type=int, default=None, help="Optional bench depth")
    p.add_argument("--taskset", default=None, help="CPU affinity for taskset (e.g. 3)")
    args = p.parse_args()

    print(f"baseline:  {args.baseline}")
    print(f"candidate: {args.candidate}")
    print(f"mode: {args.mode}  rounds: {args.rounds}  warmup: {args.warmup}")
    if args.taskset:
        print(f"taskset: {args.taskset}")
    print()

    for i in range(args.warmup):
        bench_once(args.baseline, args.mode, args.depth, args.taskset)
        bench_once(args.candidate, args.mode, args.depth, args.taskset)
        print(f"warmup {i + 1} done")

    base_nps: list[float] = []
    cand_nps: list[float] = []
    base_nodes_set: set[int] = set()
    cand_nodes_set: set[int] = set()

    for i in range(args.rounds):
        b_nodes, b_nps = bench_once(args.baseline, args.mode, args.depth, args.taskset)
        c_nodes, c_nps = bench_once(args.candidate, args.mode, args.depth, args.taskset)
        base_nps.append(b_nps)
        cand_nps.append(c_nps)
        base_nodes_set.add(b_nodes)
        cand_nodes_set.add(c_nodes)
        delta = (c_nps / b_nps - 1) * 100
        print(f"round {i + 1:2}: base={b_nps:>9,} nps  cand={c_nps:>9,} nps  delta={delta:+.2f}%")

    if len(base_nodes_set) > 1:
        print(f"WARNING: baseline node count varied: {sorted(base_nodes_set)}")
    if len(cand_nodes_set) > 1:
        print(f"WARNING: candidate node count varied: {sorted(cand_nodes_set)}")

    b_mean = statistics.fmean(base_nps)
    c_mean = statistics.fmean(cand_nps)
    b_ci = ci95(base_nps)
    c_ci = ci95(cand_nps)
    overall_delta = (c_mean / b_mean - 1) * 100

    # Simple statistical significance: check if CI intervals overlap
    b_lo, b_hi = b_mean - b_ci, b_mean + b_ci
    c_lo, c_hi = c_mean - c_ci, c_mean + c_ci
    overlapping = not (c_lo > b_hi or b_lo > c_hi)
    sig_note = "(intervals overlap — not significant at 95%)" if overlapping else "(non-overlapping 95% CIs)"

    print()
    print(f"baseline:  {b_mean:>10,.0f} nps  ±{b_ci:>6,.0f}  nodes={next(iter(base_nodes_set))}")
    print(f"candidate: {c_mean:>10,.0f} nps  ±{c_ci:>6,.0f}  nodes={next(iter(cand_nodes_set))}")
    print(f"delta:     {overall_delta:+.2f}%  {sig_note}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

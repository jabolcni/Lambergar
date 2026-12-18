#!/usr/bin/env python3
"""
Bulk deep-rescoring pipeline for Lambergar NNUE training data.

Pipeline:
  1. Stratified sample from the source .binpack (equal-ish across the 8
     piece-count buckets, |stored_score| <= max-score), via the Zig sampler.
  2. Split the sample across N parallel single-threaded engine workers.
  3. Each worker re-analyzes its slice at the requested depth via UCI,
     writing (pos_hex, new_score, result, ply, rule50) lines incrementally.
  4. Orchestrator polls worker progress files, printing done/speed/ETA.
  5. Merge all worker outputs into one new .binpack file: same positions,
     same result/ply/rule50, score replaced by the deep re-analysis.

Usage:
  python3 rescore.py --depth 14 --n-positions 100000000
  python3 rescore.py --depth 14 --n-positions 2000 --workers 4   # quick test
"""
import argparse
from pathlib import Path
import csv
import os
import random
import struct
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parent.parent
ENGINE_CWD = str(ROOT)
ENGINE = os.environ.get("LAMBERGAR_ENGINE", str(ROOT / "zig-out/bin/lambergar"))
SAMPLER = os.environ.get("LAMBERGAR_SAMPLER", str(ROOT / "nnue_trainer/binpack_sample_fen"))
EVALFILE = os.environ.get("LAMBERGAR_EVALFILE", str(ROOT / "src/savsek.nnue"))
DEFAULT_SOURCE = str(ROOT / "data/train.binpack")

RECORD_SIZE = 34
HEADER_SIZE = 8
CHUNK_RECORDS = 30_000


def signed_to_unsigned(a):
    r = a & 0xFFFF
    if r & 0x8000:
        r ^= 0x7FFF
    return ((r << 1) | (r >> 15)) & 0xFFFF


def mate_to_cp(mate):
    # Encode forced-mate scores into the i16 cp field: far outside the
    # normal eval range (corpus max is ~800cp) so sigmoid(score/600)
    # saturates correctly, closer to 0 the longer the mate.
    mag = 10000 - min(abs(mate), 900) * 10
    return mag if mate > 0 else -mag


def encode_record(pos_hex, score, result, ply, rule50):
    pos_bytes = bytes.fromhex(pos_hex)
    assert len(pos_bytes) == 24
    move = b"\x00\x00"
    score_u = signed_to_unsigned(score)
    result_u = signed_to_unsigned(result)
    pr = (ply & 0x3FFF) | (result_u << 14)
    rec = (
        pos_bytes
        + move
        + struct.pack(">H", score_u)
        + struct.pack(">H", pr)
        + struct.pack(">H", rule50)
        + b"\x00\x00"
    )
    assert len(rec) == RECORD_SIZE
    return rec


# ---------------------------------------------------------------------------
# Worker mode: run one engine instance over one CSV slice
# ---------------------------------------------------------------------------

# Column order written by the orchestrator into the shuffled sample file.
# Workers seek() into the middle of that file, past the header, so they
# can't rely on csv.DictReader's header auto-detection — this fixed order
# is the contract between the two.
SAMPLE_COLUMNS = ["fen", "pos_hex", "stored_score", "result", "ply", "rule50", "bucket"]


def run_worker(sample_csv, byte_offset, n_lines, depth, out_path, progress_path):
    proc = subprocess.Popen(
        [ENGINE], cwd=ENGINE_CWD,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        text=True, bufsize=1,
    )

    def send(cmd):
        proc.stdin.write(cmd + "\n")
        proc.stdin.flush()

    def read_until(token):
        lines = []
        while True:
            line = proc.stdout.readline()
            if not line:
                break
            lines.append(line)
            if token in line:
                break
        return lines

    send("uci")
    read_until("uciok")
    send(f"setoption name EvalFile value {EVALFILE}")
    send("isready")
    read_until("readyok")

    sf = open(sample_csv, newline="")
    sf.seek(byte_offset)
    reader = csv.reader(sf)

    out_f = open(out_path, "w", buffering=1)
    done = 0
    last_report = 0
    for _ in range(n_lines):
        fields = next(reader)
        row = dict(zip(SAMPLE_COLUMNS, fields))
        send(f"position fen {row['fen']}")
        send(f"go depth {depth}")
        lines = read_until("bestmove")

        score_cp = None
        for line in lines:
            if not line.startswith("info") or " score " not in line:
                continue
            parts = line.split()
            if "cp" in parts:
                score_cp = int(parts[parts.index("cp") + 1])
            elif "mate" in parts:
                score_cp = mate_to_cp(int(parts[parts.index("mate") + 1]))

        if score_cp is not None:
            score_cp = max(-32000, min(32000, score_cp))
            out_f.write(f"{row['pos_hex']},{score_cp},{row['result']},{row['ply']},{row['rule50']}\n")

        done += 1
        if done - last_report >= 20 or done == n_lines:
            with open(progress_path, "w") as pf:
                pf.write(str(done))
            last_report = done

    sf.close()
    out_f.close()
    send("quit")
    try:
        proc.wait(timeout=5)
    except Exception:
        proc.kill()


# ---------------------------------------------------------------------------
# Orchestrator mode
# ---------------------------------------------------------------------------

def fmt_eta(seconds):
    if seconds < 0 or seconds != seconds or seconds == float("inf"):
        return "?"
    seconds = int(seconds)
    d, seconds = divmod(seconds, 86400)
    h, seconds = divmod(seconds, 3600)
    m, s = divmod(seconds, 60)
    if d > 0:
        return f"{d}d {h}h {m}m"
    if h > 0:
        return f"{h}h {m}m"
    return f"{m}m {s}s"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--depth", type=int, default=None, help="search depth for rescoring")
    ap.add_argument("--n-positions", type=int, default=None, help="total positions to sample+rescore")
    ap.add_argument("--max-score", type=int, default=450, help="only sample |stored_score| <= this")
    ap.add_argument("--workers", type=int, default=20)
    ap.add_argument("--source", default=DEFAULT_SOURCE)
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--workdir", default=None, help="scratch dir (default: auto-named next to this script)")
    ap.add_argument("--out", default=None, help="output .binpack path (default: <workdir>/rescored.binpack)")
    ap.add_argument("--worker", nargs=6,
                     metavar=("SAMPLE_CSV", "BYTE_OFFSET", "N_LINES", "DEPTH", "OUT", "PROGRESS"),
                     help=argparse.SUPPRESS)  # internal: run as a single worker
    args = ap.parse_args()

    if args.worker:
        sample_csv, byte_offset, n_lines, depth, out, progress = args.worker
        run_worker(sample_csv, int(byte_offset), int(n_lines), int(depth), out, progress)
        return

    if args.depth is None or args.n_positions is None:
        ap.error("--depth and --n-positions are required")

    script = os.path.abspath(__file__)
    workdir = args.workdir or os.path.join(os.path.dirname(script), f"rescore_run_d{args.depth}_n{args.n_positions}")
    os.makedirs(workdir, exist_ok=True)
    out_path = args.out or os.path.join(workdir, "rescored.binpack")
    if os.path.exists(out_path):
        print(f"Output {out_path} already exists, refusing to overwrite.")
        sys.exit(1)

    sample_csv = os.path.join(workdir, "sample.csv")
    print(f"[1/3] Sampling {args.n_positions} positions from {args.source} "
          f"(|score|<={args.max_score}, stratified across 8 buckets)...")
    subprocess.run([SAMPLER, args.source, str(args.n_positions), str(args.max_score),
                     sample_csv, str(args.seed)], check=True)

    with open(sample_csv, newline="") as f:
        header = f.readline()
        rows = f.readlines()
    n_sampled = len(rows)
    print(f"  actually sampled: {n_sampled}")

    # sample.csv is grouped by bucket (all of bucket 0, then bucket 1, ...).
    # Splitting that into contiguous chunks means each worker gets ~1 bucket's
    # worth of work — and per-position search cost varies hugely by bucket
    # (a bucket-7 near-full-board position has far more legal moves at depth
    # 14 than a sparse bucket-0 endgame), so contiguous chunking creates
    # severe stragglers: fast workers finish and idle while slow ones grind
    # on alone. Shuffle first so every worker gets a proportional mix.
    rnd = random.Random(args.seed)
    rnd.shuffle(rows)

    # Rewrite sample.csv in shuffled order (no separate per-worker copies —
    # those were pure duplication of the same bytes). Workers seek() directly
    # into their slice instead of reading a dedicated file.
    shuffled_csv = os.path.join(workdir, "sample_shuffled.csv")
    chunk_size = (n_sampled + args.workers - 1) // args.workers
    worker_offsets = []
    with open(shuffled_csv, "w", newline="") as f:
        f.write(header)
        for w in range(args.workers):
            lo = w * chunk_size
            hi = min(lo + chunk_size, n_sampled)
            if lo >= hi:
                break
            worker_offsets.append((f.tell(), hi - lo))
            f.writelines(rows[lo:hi])
    os.remove(sample_csv)
    del rows  # no longer needed, and this can be a multi-GB list at 100M+ scale

    print(f"[2/3] Rescoring across {len(worker_offsets)} workers (shuffled for balance) at depth {args.depth}...")
    out_paths = []
    progress_paths = []
    procs = []
    for w, (byte_offset, n_lines) in enumerate(worker_offsets):
        out_p = os.path.join(workdir, f"out_{w:03d}.csv")
        prog_p = os.path.join(workdir, f"progress_{w:03d}.txt")
        with open(prog_p, "w") as f:
            f.write("0")
        out_paths.append(out_p)
        progress_paths.append(prog_p)
        p = subprocess.Popen([sys.executable, script, "--worker",
                               shuffled_csv, str(byte_offset), str(n_lines),
                               str(args.depth), out_p, prog_p])
        procs.append(p)

    n_workers_active = len(procs)
    print(f"  {n_workers_active} workers launched, {chunk_size} positions each\n")

    t_start = time.time()
    last_check_time = t_start
    last_check_total = 0
    while any(p.poll() is None for p in procs):
        time.sleep(15)
        total_done = 0
        for pp in progress_paths:
            try:
                with open(pp) as f:
                    total_done += int(f.read().strip() or "0")
            except (FileNotFoundError, ValueError):
                pass

        now = time.time()
        window_dt = now - last_check_time
        window_done = total_done - last_check_total
        inst_rate = window_done / window_dt if window_dt > 0 else 0.0
        overall_rate = total_done / (now - t_start) if now > t_start else 0.0
        remaining = n_sampled - total_done
        eta = remaining / inst_rate if inst_rate > 0 else float("inf")

        pct = 100.0 * total_done / n_sampled if n_sampled else 0.0
        failed = [i for i, p in enumerate(procs) if p.poll() is not None and p.returncode != 0]
        fail_note = f"  [{len(failed)} WORKER(S) FAILED: {failed}]" if failed else ""
        print(f"  {total_done:>10}/{n_sampled}  ({pct:5.1f}%)  "
              f"rate={inst_rate:6.1f} pos/s (avg {overall_rate:6.1f})  ETA={fmt_eta(eta)}{fail_note}", flush=True)

        last_check_time = now
        last_check_total = total_done

    for p in procs:
        p.wait()

    failed = [i for i, p in enumerate(procs) if p.returncode != 0]
    if failed:
        print(f"\nERROR: {len(failed)}/{len(procs)} worker(s) exited with a non-zero code: {failed}")
        print("Refusing to merge — fix the underlying issue and re-run rather than trust a partial/corrupt result.")
        sys.exit(1)

    total_time = time.time() - t_start
    print(f"\n  Rescoring finished in {fmt_eta(total_time)} "
          f"({n_sampled/total_time:.1f} pos/s average)\n")

    print(f"[3/3] Merging results into {out_path}...")
    n_written = 0
    with open(out_path, "wb") as outf:
        buf = []
        def flush_chunk():
            nonlocal n_written
            if not buf:
                return
            payload = b"".join(buf)
            outf.write(b"BINP" + struct.pack("<I", len(payload)) + payload)
            n_written += len(buf)
            buf.clear()

        for op in out_paths:
            if not os.path.exists(op):
                continue
            with open(op) as f:
                for line in f:
                    pos_hex, score, result, ply, rule50 = line.strip().split(",")
                    buf.append(encode_record(pos_hex, int(score), int(result), int(ply), int(rule50)))
                    if len(buf) >= CHUNK_RECORDS:
                        flush_chunk()
        flush_chunk()

    print(f"  wrote {n_written} rescored records to {out_path}")
    print(f"\nDone. Workdir (chunks/logs) kept at {workdir} — safe to delete once you've verified the output.")


if __name__ == "__main__":
    main()

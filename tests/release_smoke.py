#!/usr/bin/env python3
"""Exercise tournament UCI commands without optional Python packages."""

import argparse
from pathlib import Path
import queue
import subprocess
import threading
import time


class Engine:
    def __init__(self, path):
        self.process = subprocess.Popen([str(path)], stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                        text=True, bufsize=1)
        self.lines = queue.Queue()
        self.reader = threading.Thread(target=self.read_output, daemon=True)
        self.reader.start()

    def read_output(self):
        for line in self.process.stdout:
            self.lines.put(line.rstrip())
        self.lines.put(None)

    def send(self, command):
        self.process.stdin.write(command + "\n")
        self.process.stdin.flush()

    def until(self, prefix, timeout=15):
        deadline = time.monotonic() + timeout
        seen = []
        while True:
            try:
                line = self.lines.get(timeout=max(0, deadline - time.monotonic()))
            except queue.Empty:
                raise AssertionError(f"timeout waiting for {prefix}: {seen[-8:]}") from None
            assert line is not None, f"engine exited while waiting for {prefix}: {seen[-8:]}"
            seen.append(line)
            if line.startswith(prefix):
                return seen

    def ready(self):
        self.send("isready")
        self.until("readyok")

    def search(self, position, go, expected=None):
        self.send(position)
        self.send(go)
        lines = self.until("bestmove ")
        move = lines[-1].split()[1]
        if expected is not None:
            assert move == expected, (position, go, move, expected, lines)
        else:
            assert move not in ("0000", "a1a1"), (go, move)
        return move

    def close(self):
        if self.process.poll() is None:
            self.send("quit")
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        self.process.stdin.close()
        self.reader.join(timeout=2)
        self.process.stdout.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", required=True, type=Path)
    parser.add_argument("--bench", action="store_true", help="Also verify NNUE/HCE node counts")
    args = parser.parse_args()
    path = args.engine.resolve()
    engine = Engine(path)
    try:
        engine.send("uci")
        handshake = engine.until("uciok")
        assert "id name Lambergar 1.6" in handshake, handshake
        assert any(line.startswith("option name UseNNUE type check default true") for line in handshake)
        overhead_option = next(line for line in handshake if line.startswith("option name MoveOverhead type spin "))
        default_overhead = int(overhead_option.split(" default ")[1].split()[0])
        engine.ready()
        engine.send("ucinewgame")
        engine.ready()
        engine.send("setoption name Hash value 16")
        engine.ready()
        engine.search("position startpos", "go depth 8")
        engine.search("position startpos", "go wtime 1000 btime 1000 winc 10 binc 10")
        engine.search("position startpos moves e2e4", "go wtime 1000 btime 1000 winc 10 binc 10")
        engine.send("setoption name MoveOverhead value 5000")
        engine.send("position startpos")
        engine.send("go movetime 1000")
        no_budget = engine.until("bestmove ")
        assert no_budget[-1].split()[1] not in ("0000", "a1a1"), no_budget
        assert not any(line.startswith("info depth ") for line in no_budget), no_budget
        engine.send(f"setoption name MoveOverhead value {default_overhead}")
        engine.send("setoption name MoveOverhead value invalid")
        engine.send("setoption name MoveOverhead value 5001")
        engine.ready()
        engine.search("position startpos", "go searchmoves e2e4 depth 6", "e2e4")
        engine.search("position fen 7k/6Q1/6K1/8/8/8/8/8 b - - 0 1", "go depth 4", "0000")
        engine.search("position fen 7k/5Q2/6K1/8/8/8/8/8 b - - 0 1", "go depth 4", "0000")
        engine.send("setoption name UCI_Chess960 value true")
        engine.search("position startposfrc 0", "go depth 6")
        engine.send("setoption name UCI_Chess960 value false")
        engine.send("setoption name Threads value 2")
        engine.ready()
        engine.search("position startpos", "go depth 8")
        engine.search("position startpos", "go movetime 50")
        engine.search("position fen 7k/6Q1/6K1/8/8/8/8/8 b - - 0 1", "go depth 4", "0000")
        engine.send("setoption name Hash value invalid")
        engine.send("setoption name Threads value invalid")
        engine.ready()
        engine.search("position startpos", "go depth 6")
    finally:
        engine.close()
    if args.bench:
        for command, expected in [("bench", 4795555), ("benchhce", 5030844)]:
            output = subprocess.check_output([str(path), command], text=True, timeout=120)
            assert int(output.split()[0]) == expected, output
            print(output.strip())
    print("PASS: identity, NNUE default, root restriction, terminal positions, Chess960, threads, time limit and invalid options")


if __name__ == "__main__":
    main()

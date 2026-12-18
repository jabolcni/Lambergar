# Lambergar 1.6: basic setup

Lambergar is a UCI engine. Install the executable in your chess GUI and keep the default `UseNNUE=true` for tournament play. The NNUE is embedded.

## Builds

| Package | Platform | Minimum CPU |
| --- | --- | --- |
| Windows AVX2 | 64-bit Windows | x86-64-v3 (AVX2, BMI1/2, FMA and the other v3 features) |
| Windows AVX-512 | 64-bit Windows | x86-64-v4, including AVX-512F/BW/CD/DQ/VL |
| Linux AVX2 | 64-bit Linux with glibc | x86-64-v3 |
| Linux AVX2 static | 64-bit Linux; musl statically linked | x86-64-v3 |
| Intel macOS AVX2 | Intel macOS | x86-64-v3 |

AVX2 is the general release choice. AVX-512 is optional and is not necessarily
faster on every compatible processor. These packages do not target older CPUs or
Apple Silicon. The portable builds do not require AVX-VNNI. Supported native
builds retain the specialized AVX-VNNI routines.

For a Windows executable used on the same PC that builds it, run
`zig build -Dcpu=native` from Windows with Zig 0.15.1. This allows the compiler
to use that CPU's features, including the engine's AVX-VNNI NNUE path when the
CPU supports it. The resulting executable may not run on other PCs; use the
portable AVX2 package for distribution.

On Linux and macOS, set the executable permission if necessary (`chmod +x` on the chosen executable).

## UCI configuration

- `Hash`: 1-4096 MB; default 128 MB.
- `LargePages` (Windows only): default false. When enabled, the transposition
  table tries Windows large pages. The account needs the **Lock pages in memory**
  user right; if allocation fails, the engine uses normal pages and reports
  `info string LargePages active: false`. Changing this setting clears the hash.
  Large pages may improve hash lookup speed, but should be benchmarked on the
  machine and hash size used for play.
- `Threads`: 1-8; set the value required by the tournament.
- `MoveOverhead`: 0-5000 ms reserved for scheduling and move delivery; default
  50 ms on Windows and 10 ms elsewhere. Increase this on a machine that loses
  games on time under load. For fastchess, use e.g. `option.MoveOverhead=100`.
- `UseNNUE`: default true. HCE remains available for development and tuning.
- `EvalFile`: optional compatible external NNUE. Leave empty for the bundled net.
- `UCI_Chess960`: enable for Chess960 events.
- `SyzygyPath`: optional tablebase directories; tablebase files are not bundled.
- `SyzygyProbeDepth`: 0-127; higher values defer interior probing to deeper nodes.
- `Debug`: diagnostic output; leave false for tournament play.

Search tuning parameters are hidden in normal builds. `-Dtuning=true` exposes them
for tuning scripts; it is not needed for tournament use.

## Identification and verification

The engine reports `id name Lambergar 1.6` and `id author Janez Podobnik`.
With the embedded network and default parameters, `bench` must report
**4,795,555 nodes**. NPS varies with hardware and load. `benchhce` reports
**5,030,844 nodes**. `selftest` and `perft` provide additional checks.

The standalone binaries are listed in `SHA256SUMS`. Verify each download against
that file. The license, third-party notices, release guide, and network provenance
are available in the repository.

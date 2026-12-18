# NNUE data utilities

The bundled network provenance is in [docs/NETWORK.md](../docs/NETWORK.md).
The 700-million-position training dataset and neural-network training framework
are not bundled here. These utilities convert, filter, inspect and shuffle data.

The standalone Zig tools use Zig 0.15.1. Tools using `std.posix.mmap` require a
POSIX host; Linux is the tested development platform. Build only the helpers needed:

```sh
zig build-exe nnue_trainer/bin_to_binpack.zig -O ReleaseFast -femit-bin=nnue_trainer/bin_to_binpack
zig build-exe nnue_trainer/binpack_sample_fen.zig -O ReleaseFast -femit-bin=nnue_trainer/binpack_sample_fen
```

Run a helper without arguments to see its usage (it may return a nonzero status).
`bin40_stats`, `binpack_stats`, `binpack_bucket_stats`, `binpack_rule50_stats`,
`binpack_dup_stats`, `binpack_ply_diversity_stats` and `binpack_swing_stats` inspect
data. `filter_binpack` filters data; `shuffle_binpack_fast` shuffles it. The
corresponding `.zig` files contain command-line usage and format details.

Python utilities include `bin_to_binpack.py`, `combine_binpacks.py`,
`shuffle_binpack.py` and `validate_bin.py`. Optional dependencies are listed in
`requirements-tools.txt`. Prefer the Zig tools for large datasets.

`rescore.py` and `eval_error_stats.py` are optional analysis utilities. Supply a
local dataset using `--source` and build `binpack_sample_fen` first. Environment
overrides are `LAMBERGAR_ENGINE` and `LAMBERGAR_SAMPLER`; `rescore.py` also accepts
`LAMBERGAR_EVALFILE`. Defaults use paths inside this repository. Rescoring creates
new labels and is separate from the provenance of the bundled release network.

# Bundled NNUE network

Lambergar 1.6 includes `src/savsek.nnue`, created and trained by Janez Podobnik.
The network was trained solely on the author's own dataset of **700 million
positions**, generated using the freshly tuned Lambergar HCE evaluation.
No external training datasets were used.

The network is distributed with Lambergar under the repository's MIT license.
It is embedded in each release executable; no separate network download is needed.
`EvalFile` can load a compatible external network. Older Lambergar network formats
may be incompatible with this version.

The evaluator uses HalfKAv2^ features, 128 accumulator neurons per perspective,
32-neuron hidden layers, eight material-based output buckets, and a PSQT branch.
AVX2 and AVX-VNNI paths calculate the same integer evaluation. Release packages
use an AVX2 fallback that does not require AVX-VNNI; native builds use the specialized
AVX-VNNI path when the selected CPU supports it.

SHA-256 of `savsek.nnue`:

```text
5eb7f964e9b3052094a18da2330f8f309e923c0637645fcd87d87be3fbac3b32
```

The utilities in `nnue_trainer/` support conversion, filtering, shuffling and analysis; they are
not a bundled training dataset or a complete neural-network training framework.

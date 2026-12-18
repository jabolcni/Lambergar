"""Build portable Lambergar binaries and SHA256SUMS with Zig 0.15.1."""

import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parent
TARGETS = {
    "win-avx2": ("x86_64-windows", "x86_64_v3", "win-AVX2", ".exe"),
    "win-avx512": ("x86_64-windows", "x86_64_v4", "win-AVX-512", ".exe"),
    "linux-avx2": ("x86_64-linux", "x86_64_v3", "linux-avx2", ""),
    "linux-static": ("x86_64-linux-musl", "x86_64_v3", "linux-avx2-static", ""),
    "macos-avx2": ("x86_64-macos", "x86_64_v3", "macos-avx2", ""),
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zig", default="zig", help="Zig 0.15.1 executable")
    parser.add_argument("--bin-dir", type=Path, default=ROOT / "dist")
    parser.add_argument("--targets", nargs="+", choices=TARGETS, default=list(TARGETS))
    args = parser.parse_args()
    output = args.bin_dir.resolve()
    if output == ROOT:
        parser.error("choose an output directory other than the repository root")
    version = re.search(r'id name Lambergar ([0-9][0-9.]*)\\n',
                        (ROOT / "src/uci.zig").read_text())[1]
    found = subprocess.check_output([args.zig, "version"], text=True).strip()
    if found != "0.15.1":
        parser.error(f"release builds require Zig 0.15.1, found {found}")

    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="lambergar-release-") as temporary:
        stage = Path(temporary)
        artifacts = []
        build_root = stage / "source"
        build_root.mkdir()
        shutil.copy2(ROOT / "build.zig", build_root / "build.zig")
        shutil.copytree(ROOT / "src", build_root / "src",
                        ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
        for key in dict.fromkeys(args.targets):
            target, cpu, suffix, extension = TARGETS[key]
            stem = f"lambergar-{version}-x86_64-{suffix}"
            prefix = stage / f"build-{key}"
            print(f"Building {stem}: {target}, {cpu}", flush=True)
            subprocess.run([args.zig, "build", f"-Dtarget={target}", f"-Dcpu={cpu}",
                            "-Dstrip=true", "--prefix", str(prefix)], cwd=build_root,
                           check=True)
            built = prefix / "bin" / f"lambergar{extension}"
            if not built.is_file():
                raise SystemExit(f"build produced no binary: {built}")
            binary = stage / f"{stem}{extension}"
            shutil.copy2(built, binary)
            artifacts.append(binary)

        built_names = {artifact.name for artifact in artifacts}
        binary_names = {f"lambergar-{version}-x86_64-{suffix}{extension}"
                        for _, _, suffix, extension in TARGETS.values()}
        artifacts.extend(path for path in output.iterdir() if path.is_file()
                         and path.name in binary_names and path.name not in built_names)
        manifest = stage / "SHA256SUMS"
        manifest.write_text("".join(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n"
                                    for path in sorted(artifacts)))
        artifacts.append(manifest)
        for artifact in artifacts:
            if artifact.parent == output:
                continue
            # The build directory may be on a different filesystem from dist/.
            # Copy to a sibling first so the final replacement is atomic.
            incoming = output / f".{artifact.name}.incoming"
            shutil.copy2(artifact, incoming)
            os.replace(incoming, output / artifact.name)
            print(f"Wrote {output / artifact.name}", flush=True)


if __name__ == "__main__":
    main()

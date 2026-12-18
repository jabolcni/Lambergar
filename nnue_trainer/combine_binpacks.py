import os
import sys
import argparse
import struct
from pathlib import Path

RECORD_SIZE = 34
HEADER_SIZE = 8
MAGIC = b"BINP"


def scan_binpack(filepath):
    """
    Walks every chunk header in a .binpack file without reading payloads.
    Returns (record_count, error) — error is None if the file is a
    well-formed sequence of BINP chunks covering it exactly, with every
    payload size a multiple of RECORD_SIZE.
    """
    size = os.path.getsize(filepath)
    offset = 0
    records = 0
    with open(filepath, "rb") as f:
        while offset < size:
            header = f.read(HEADER_SIZE)
            if len(header) < HEADER_SIZE:
                return records, f"truncated chunk header at offset {offset}"
            if header[0:4] != MAGIC:
                return records, f"bad magic at offset {offset} (got {header[0:4]!r})"
            payload_size = struct.unpack("<I", header[4:8])[0]
            if payload_size % RECORD_SIZE != 0:
                return records, f"chunk payload at offset {offset} is {payload_size} bytes, not a multiple of {RECORD_SIZE}"
            chunk_end = offset + HEADER_SIZE + payload_size
            if chunk_end > size:
                return records, f"chunk at offset {offset} claims {payload_size} payload bytes but file ends first"
            f.seek(payload_size, os.SEEK_CUR)
            records += payload_size // RECORD_SIZE
            offset = chunk_end
    return records, None


def combine_binpacks(binpack_files, output_file):
    print(f"--- Combining {len(binpack_files)} .binpack files ---")

    total_records_expected = 0
    file_stats = []
    had_error = False

    # Step 1: analysis and per-file structural validation
    for file_path in binpack_files:
        records, error = scan_binpack(file_path)
        file_stats.append((file_path, records, error))
        total_records_expected += records
        status = "OK" if error is None else f"ERROR: {error}"
        print(f"  {Path(file_path).name:<40} | Records: {records:>12,} | Status: {status}")
        if error is not None:
            had_error = True

    print("-" * 80)
    if had_error:
        print("ABORTING: one or more input files failed structural validation.")
        print("A .binpack can't be safely truncated-and-continued the way a flat")
        print(".bin file can — fix or exclude the bad file(s) and re-run.")
        return False

    total_size_expected = sum(os.path.getsize(fp) for fp in binpack_files)
    print(f"Total expected records: {total_records_expected:,}")
    print(f"Total expected size:    {total_size_expected:,} bytes")
    print("-" * 80)

    if os.path.exists(output_file):
        print(f"Error: output file {output_file} already exists. Refusing to overwrite.")
        return False

    # Step 2: combination. Chunks are self-contained, so whole-file
    # concatenation is valid — no need to re-frame anything.
    print(f"Writing to {output_file}...")
    try:
        with open(output_file, "wb") as outfile:
            for file_path, _, _ in file_stats:
                with open(file_path, "rb") as infile:
                    while True:
                        chunk = infile.read(4 * 1024 * 1024)
                        if not chunk:
                            break
                        outfile.write(chunk)
    except Exception as e:
        print(f"An error occurred during merging: {e}")
        return False

    # Step 3: final validation — re-scan the actual output file
    print("\n--- Final Validation ---")
    final_records, final_error = scan_binpack(output_file)
    final_size = os.path.getsize(output_file)

    print(f"  Expected records: {total_records_expected:,}")
    print(f"  Actual records:   {final_records:,}")
    print(f"  Expected size:    {total_size_expected:,} bytes")
    print(f"  Actual size:      {final_size:,} bytes")
    print(f"  Structurally valid: {'Yes' if final_error is None else 'No (' + final_error + ')'}")

    if final_records == total_records_expected and final_error is None and final_size == total_size_expected:
        print("\nSUCCESS: Combined file validated correctly!")
        return True
    else:
        print("\nWARNING: Validation failed! Do not use this output file.")
        return False


def main():
    parser = argparse.ArgumentParser(description="Combine multiple .binpack files into one, with structural validation.")
    parser.add_argument("output", help="Output combined .binpack path")
    parser.add_argument("inputs", nargs="*", help="Explicit .binpack files to combine, in order")
    parser.add_argument("--folder", help="Instead of explicit inputs, combine all *.binpack files in this folder (sorted by name)")
    parser.add_argument("--ext", default=".binpack", help="File extension to glob when using --folder (default: .binpack)")
    args = parser.parse_args()

    if args.folder and args.inputs:
        parser.error("pass either explicit input files or --folder, not both")
    if not args.folder and not args.inputs:
        parser.error("pass explicit input files or --folder")

    if args.folder:
        folder = Path(args.folder)
        if not folder.is_dir():
            print(f"Error: {args.folder} is not a directory.")
            sys.exit(1)
        binpack_files = sorted(str(p) for p in folder.glob(f"*{args.ext}") if p.is_file())
        if not binpack_files:
            print(f"No files with extension '{args.ext}' found in {args.folder}")
            sys.exit(1)
    else:
        binpack_files = args.inputs
        for fp in binpack_files:
            if not os.path.isfile(fp):
                print(f"Error: {fp} does not exist.")
                sys.exit(1)

    ok = combine_binpacks(binpack_files, args.output)
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()

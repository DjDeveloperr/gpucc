#!/usr/bin/env python3
"""Compare cold Pass 0 timings and exact -E output from two gpucc binaries.

    python3 scripts/bench_pp_tiles.py /path/to/baseline/gpucc ./build/gpucc

Use --oversized to also exercise a single gap beyond the 256-tile cap.
"""

import argparse
import os
from pathlib import Path
import re
import statistics
import subprocess
import tempfile


def generate(path, oversized):
    with path.open("w") as f:
        f.write("#define PICK(a,b,c) ((a) + (b) - (c))\n")
        # Move the start relative to the 256-byte DFA grid. Each call spans
        # several candidate cuts and contains misleading parentheses.
        for group in range(24):
            f.write(f"#define BIAS_{group} {group}\n")
            f.write(f"unsigned t{group}[] = {{\n")
            for i in range(240):
                f.write(f"PICK(({i}u + BIAS_{group}),\n")
                f.write('    sizeof(")(\\"(") + /* ' + ")(" * (155 + i % 63) + " */\n")
                f.write("    ('(' + __LINE__), // )))\n    ((1u))),\n")
            f.write("};\n")

        # A long macro body triggers heavy classification and denser cuts.
        f.write("#define REPEAT(x) ((x)" + " + 1u" * 80 + ")\n")
        f.write("unsigned heavy[] = {\n" + "REPEAT(7),\n" * 4096 + "};\n")
        f.write("#undef REPEAT\nunsigned raw[] = {\n" + "1, 2, 3, 4,\n" * 4096 + "};\n")
        if oversized:
            f.write("#define ONE 1\nunsigned large[] = {\n")
            # 45 * 256 byte splits land between 512-byte scan boundaries.
            f.write(("PICK(ONE,\n/*" + ")(" * 500 + "*/ 1,\n1),\n") * 17100)
            f.write("};\n")


def measure(binary, source, output):
    env = dict(os.environ, GPUCC_TRACE="1")
    env.pop("GPUCC_DAEMON", None)
    output.unlink(missing_ok=True)
    proc = subprocess.run(
        [binary, "--target=aarch64-linux-gnu", "-E", "-P", source, "-o", output],
        env=env, stderr=subprocess.PIPE, text=True,
    )
    tile = re.search(r"\bpgc=([\d.]+)", proc.stderr)
    stage = re.search(r"\bPass0=([\d.]+)ms", proc.stderr)
    if proc.returncode or not tile or not stage or not output.is_file() or not output.stat().st_size:
        raise SystemExit(f"{binary} failed or missing Pass 0 trace/output\n{proc.stderr}")
    return float(tile[1]), float(stage[1])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline")
    parser.add_argument("candidate")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--oversized", action="store_true")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")

    with tempfile.TemporaryDirectory() as tmp:
        source = Path(tmp) / "tiles.c"
        generate(source, args.oversized)
        samples = [[], []]
        reference = None
        for i in range(args.runs):
            for j in (i % 2, 1 - i % 2):
                binary = (args.baseline, args.candidate)[j]
                out = Path(tmp) / "tiles.i"
                samples[j].append(measure(binary, source, out))
                data = out.read_bytes()
                if reference is None:
                    reference = data
                elif data != reference:
                    raise SystemExit(f"{binary} run {i + 1} differs from first baseline output")
        print(f"Matched {len(reference)} bytes across {2 * args.runs} runs")
        for label, results in zip(("baseline", "candidate"), samples):
            tile, stage = map(statistics.median, zip(*results))
            print(f"{label} median pgc={tile:.2f} ms Pass0={stage:.2f} ms")


if __name__ == "__main__":
    main()

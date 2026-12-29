# Running Mesa utility checks on AArch64

Use a trusted Meson build with a completed ARM64 utility library, a
[parity report](arm64-parity.md) from `--source-db`, and retained candidate
objects from `--objects`. Capture with `--verify-reference` and run at least
two GPU compilations per file. Use the same build tree, generated headers,
toolchain and mount paths for linking.

```sh
python3 scripts/arm64_mesa.py math /out/arm/compile_commands.json \
    /results/report.jsonl /results/objects /results/math --mesa /src
python3 scripts/arm64_mesa.py util /out/arm/compile_commands.json \
    /results/report.jsonl /results/objects /results/util --mesa /src
```

Each output directory must be new. The runner checks hashes of the command,
main source, reference object and GPU candidate. It rejects unstable runs,
changed external definitions, duplicate module selections and missing
reference controls. It permits stable objects whose bytes differ, so a
behavioral comparison can help isolate code generation problems. Passing
these tests leaves the original byte comparison unchanged.

The runner builds the C++ test harness with `aarch64-linux-gnu-g++` in
C++20 mode. It uses Mesa's bundled GoogleTest and the selected utility
module's include paths and defines. Use `--gtest DIR` to reuse ARM64
`gtest-all.o` and `gtest_main.o`. The two statically linked executables use
the same support archive and differ in their explicitly linked utility
objects. Each executable runs under `qemu-aarch64-static` with a 120-second
limit. Use `--link-only` in a cross container and run both `reference` and
`gpu` on the execution host. The runner writes `reference.map` and
`gpu.map` so you can check which object supplied each linked function.

| Suite | Objects under test | Tests |
| --- | --- | --- |
| math | float8, half_float, double, softfloat | Mesa's float8 and half_float tests |
| util | u_queue, u_thread, u_cpu_detect, u_math, ralloc, u_idalloc | Mesa's u_idalloc, u_idalloc_sparse_rollover, gc_alloc and u_cpu_detect tests, plus a 4,096-job queue test |
| containers | blob, dag, lut, rb_tree, set, sparse_array, string_buffer, u_dynarray, range_minimum_query, u_vector | The corresponding Mesa utility tests, including vector_test |
| unpack | format/u_format_unpack_neon | BGRA to RGBA conversion at widths 0 through 129 and all 16 byte alignments, with destination guard bytes |
| division | fast_idiv_by_const | Mesa's fast_idiv_by_const and fast_urem_by_const tests |

## Testing without the original support archive

For a stronger check, generate the database from the complete thin archive
with `archive-db`. Use it for the capture, source comparison and test run.
Add `--c-archive` to the test command to build separate `reference.a` and
`gpu.a` libraries. Both contain only the C members in their original order.
The runner checks the selection against the original archive, verifies all
C objects and rejects missing flags. Non-C members are listed and excluded.
A missing dependency fails the link. The link maps show which members each
executable actually used. The test harness, libc and C++ runtime still come
from the cross toolchain.

Some Mesa branches lack the utility tests listed here. The build fails
when a requested test source is absent. This covers selected C utilities.
The C++ harness, remaining library members, graphics drivers and rendering
still require separate verification.

## NIR constant folding

For a source report that includes the generated NIR constant evaluator,
use the matching Mesa build directory with its original generated headers,
`libnir.a` and `libmesa_util.a`. The following command checks 14 integer
operations at 8, 16, 32 and 64 bits with one to four components.

```sh
python3 scripts/arm64_mesa.py nir /results/nir-db.json \
    /results/nir.jsonl /results/nir-objects /results/nir-test
```

The runner validates both objects and requires complete flag replay for
the evaluator. It gives the reference entry point a unique name in a
temporary copy, then explicitly links both versions into one executable.
The test compares each lane and its poison mask for boundary values and
deterministic pseudorandom inputs. Both sides share the reference support
libraries. This check covers the evaluator's integer operations. It leaves
the byte comparison and the other NIR passes untested by this executable.
Use `--link-only` to run `qemu-aarch64-static /results/nir-test/compare`
on a separate execution host.

## NIR builder and core tests

Use `archive-db` with the completed thin archive
`src/compiler/nir/libnir.a`. Capture and compare the entire ordered database
with `--verify-reference`, `--source-db`, `--objects` and `--repeat 3`.
Run the following in the same build environment.

```sh
python3 scripts/arm64_mesa.py nir-tests /results/nir-db.json \
    /results/nir.jsonl /results/nir-objects /results/nir-tests --mesa /src
```

This suite always rebuilds separate C-only NIR archives. It requires a
stable GPU object for every C member and checks the recorded member order
against the original archive. The two test executables link the same Mesa
GoogleTest sources, `builder_tests.cpp` and `core_tests.cpp`. They share
the build's compiler, utility and BLAKE3 support archives. Only the NIR
archive changes. Review the link maps for the members each executable
actually pulls in. A successful link and test run covers those calls and
leaves whole-object byte comparisons unchanged.

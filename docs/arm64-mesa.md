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

Some Mesa branches lack the utility tests listed here. The build fails
when a requested test source is absent. This covers selected C utilities.
The C++ harness, remaining library members, graphics drivers and rendering
still require separate verification.

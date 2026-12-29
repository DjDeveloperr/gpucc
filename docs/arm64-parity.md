# Checking AArch64 object parity

Run the capture in the same build environment and at the same paths used by
the reference compiler. Use a trusted compilation database from a completed
build. Capture reads the existing objects, bypasses ccache for preprocessing,
and runs the recorded compiler with its target, include paths, defines and
optimization macros. It removes dependency output options. Capture executes
commands from the database and is intended only for trusted builds.

```sh
python3 scripts/arm64_parity.py capture /path/to/compile_commands.json /tmp/arm-inputs -j 2
python3 scripts/arm64_parity.py check /tmp/arm-inputs /tmp/results.jsonl --gpucc ./build/gpucc
python3 tests/aarch64/test_parity.py
```

The capture directory can be moved to a CUDA host. Both it and the report
path must be new. Use `--socket PATH` with a running gpucc daemon to avoid
reinitializing CUDA per invocation. The checker passes selected target options
listed in `target_flags` and compiles each preprocessed C file twice by default.
This isolates the GPU parser, optimizer, backend and ELF writer. It does not
test gpucc preprocessing, every option in the original command, or final links.

The report records the reference toolchain, command hash, input and object
hashes, requested LTO and per-file status. An exact result requires the full
ELF object to match byte for byte in every run. Different output, inconsistent
repeats, unsupported languages, other targets, missing references and files
above an optional `--max-bytes` limit all prevent success. No reference object
is used to populate a candidate path. Check that the process exited successfully
before treating the report as complete. A GPU failure aborts the run.

A compilation database can contain unbuilt targets and omit other build steps.
Check the selected build graph separately, especially for host utilities,
assembly, Rust, generated shaders and modules. Verify the reference build's
own repeatability before attributing discrepancies to gpucc. For a separate
reproducibility control, GCC LTO builds can use a fixed, unique per-object
`-frandom-seed` for both runs. Keep the unmodified baseline for comparison.

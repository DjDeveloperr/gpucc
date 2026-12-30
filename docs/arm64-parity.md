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
listed in `target_flags` and compiles each preprocessed C or C++ file twice by default.
This isolates the GPU parser, optimizer, backend and ELF writer. It does not
test gpucc preprocessing, every option in the original command, or final links.

The report records the reference toolchain, command hash, input and object
hashes, requested LTO and per-file status. An exact result requires the full
ELF object to match byte for byte in every run. Different output, inconsistent
repeats, unsupported languages, other targets, missing references and files
above an optional `--max-bytes` limit all prevent success. No reference object
is used to populate a candidate path. Check that the process exited successfully
before treating the report as complete. A GPU failure aborts the run.

For preprocessed assembly sources with the `.S` suffix, pass
`--source-db` to `check`. Re-capture older assembly rows. Every new assembly
row records `incbin_inputs` in directive order, including repeated files and
an explicit empty list when there are no directives. Capture reads the
reference preprocessor output so that includes, conditionals and macros
select the paths. Each entry records the literal name, resolved path and
SHA-256 of the entire file, including zero-byte files. For a slice, the entry
also records the byte offset and length as integers and the SHA-256 of the
selected bytes in `slice_sha256`. No binary is copied.

The checker derives the list again from the hash-checked preprocessed
assembly and checks the files before compiling and after each successful
repeat. It searches the build working directory, then `-I` directories, then
`-isystem` directories. Missing or changed evidence, including a new file
shadowing an earlier input, yields `capture-changed`. Keep the build tree
fixed. This check does not rerun the reference preprocessor or detect
changes to headers that would select a different path on a fresh run.

Use one literal quoted UTF-8 path per directive on its own line. For a slice,
write both unsigned decimal operands, as in `.incbin "blob.bin", 4, 12`.
Capture rejects escaped paths, omitted lengths, leading zeros in multi-digit
numbers and ranges that extend past the file. Files must
be regular files under the working directory or an explicit search directory,
with no parent traversal or symlinks below that directory. Absolute paths
must also fall under one of those roots. Capture limits binary inputs to
16 directives and 64 MiB total, counting the whole file for each directive.
A missing or unsupported input yields
`preprocessing-failed`.

For data, the GPU assembler accepts up to 16 distinct read-only PROGBITS
sections named `.rodata` or `.init.*` with flag `"a"`. Put each statement
on its own line. Declare exported labels with `.global` or `.globl` before
defining them. Other labels are local. Use `.incbin` with one quoted path,
`.balign`, `.align`, `.p2align`, `.byte` or `.zero` with one unsigned decimal
argument, or `.long` and `.quad` for differences between previously defined
labels in the same section. The assembler accepts empty files within a
nonempty section. Limits are 512 operations, 64 labels, 16 binary inputs,
65536-byte alignment and 64 MiB including padding. Run `tests/aarch64/data-asm.sh` to compare
complete objects with Clang, check dependencies and exercise rejection paths.

For instructions, use the default `.text` section. The device supports selected
lowercase scalar integer, shift, comparison, branch, load/store, hint and
barrier forms. Enable scalar CRC32 and CRC32C with `.arch armv8-a+crc`.
Use decimal or hexadecimal immediates with `#`. Separate statements with
newlines or semicolons. Declare exported labels with `.global` or `.globl`
before definition. Function metadata supports `.type` and `.size`.
Branches to numeric labels (`1f`, `1b`) and `.L` labels resolve locally.
Global and external `b` and `bl` targets use JUMP26 and CALL26 relocations.

Use `.weak alias` followed by `.set alias,impl` for a weak alias of a
previously defined global function. The alias inherits its value and size.
Text files may include up to 64 top-level Linux function export records.
Each record adds a local label to the symbol budget and emits an ABS64
relocation against the named function or weak alias.

```asm
.section ".export_symbol","a"
__export_symbol_alias:
.asciz ""
.ascii "" "\0"
.balign 8
.quad alias
.previous
```

Use printable ASCII without escapes, embedded quotes or semicolons for
the license and namespace. The combined limit is 128 bytes including
both terminators. The namespace may also use a single `.asciz`. The
label suffix must match the `.quad` operand.

The text assembler accepts power-of-two alignment up to 4096 bytes,
4096 instruction words including padding, 256 symbols including local
constants, 512 branch fixups, 64 register aliases and 128 macro definitions.
Expansion supports up to eight nested calls, 16 macro parameters and
`.irp` with up to 64 values and 512 bytes per expanded statement.
Nested macro definitions, arbitrary expressions, SIMD, literal pools and other
section combinations are unsupported. Run `tests/aarch64/text-asm.sh` for
a CPU test of the device routines against Clang. Set `GPUCC=./build/gpucc`
to test the complete GPU compilation path instead.

The C declaration pass also handles file-scope assembly for relative
symbol tables on AArch64. Each block selects a quoted, identifier-led
custom section with `"a"` or `"aMS",%progbits,1`, optionally aligns it
with `.balign`, defines labeled records and ends with `.previous`. A
record holds one unescaped `.asciz` string, one unsigned `.byte` or a
sequence of `.long symbol - .` references. Mergeable string sections
accept only strings. The compiler emits local labels and PREL32
relocations on the GPU. Unsupported directives, conflicting section
attributes and oversized statements fail the compilation.
Run `tests/aarch64/module-asm.sh` to check full LLVM object equality,
resolve the relative addresses in a linked ARM64 program and exercise
rejection paths.

For large PAC-ret inputs with address significance enabled, a separate
device path handles 2,048 or more file-scope assembly statements. It
requires paired relative exports and flag records, with optional used
`.modinfo` definitions. The compiler validates the surrounding declaration
regions before emitting the table. The ordinary ELF section index limit
allows up to 21,756 exports. String storage, record lengths and output
capacity also limit the input. Use `tests/aarch64/large-exports.sh` to
exercise this path, including rejection of unrelated definitions.

New captures record the original source file hash alongside the preprocessed
input hash. Source mode checks the original file against this value before
compilation and after each successful repeat. Older captures lack this
initial check. Keep included headers and generated inputs fixed throughout.
The checker records the gpucc executable hash in `driver_sha256` and
verifies it again at the end. With `--socket` this identifies the client.
Start a fresh daemon from the same executable for each compiler revision.

A compilation database can contain unbuilt targets and omit other build steps.
Check the selected build graph separately, especially for host utilities,
assembly, Rust, generated shaders and modules. Verify the reference build's
own repeatability before attributing discrepancies to gpucc.

For GCC LTO, `capture --probe-lto-seed` runs the ordinary
`--verify-reference` checks and two additional compiles with the same
`-frandom-seed` derived from the output path. The probe skips commands
that already specify a seed. The manifest records `probe_seed` and
`seeded_control` separately. A seeded status of `different` means the
two new outputs agree with each other but differ from the original object.
Only the unmodified reference determines acceptance. The probe does not
enable LTO in gpucc.

For LTO commands, each control records `lto_vs_reference` (original versus
first rebuild) and `lto_repeat` (first versus second rebuild). For a
single-unit GCC object, `units` lists the two section name suffixes.
`changed_count` counts missing, extra or differing raw LTO payloads after
matching sections without the suffix. `changed` lists up to 16 such names.
Function ordinals remain part of the name. `id_only` requires two distinct
equal-width IDs at identical positions and exact equality of every other
object byte. A null comparison means the reader could not identify both
section sets. These diagnostics never affect the whole-object verdict.

### GCC linker plugin symbol tables

Run `python3 tests/aarch64/test_lto.py -v` for the CPU-only checks. The
standalone C++ test exercises the device serializer in
`src/gpu_a64_lto.cuh`. With AArch64 GCC 16 and its linker plugin installed,
the tests also compare the complete `.gnu.lto_.symtab` and
`.gnu.lto_.ext_symtab` payloads against a small fat object. Set
`AARCH64_GCC` to select the reference compiler. The test obtains only the
declaration slots from the plugin's resolution file. The symbol names,
attributes and order are specified independently in the test.

The serializer requires resolved symbols in stream order and indices into
GCC's declaration stream.

### GCC 16 LTO options and format header

`src/gpu_a64_lto_options.cuh` generates the NUL-terminated `.gnu.lto_.opts`
payload and the eight-byte `.gnu.lto_.lto.<id>` header on device. Supply
`a64_lto::Options` with unquoted switches in driver order, the default PIE
setting and the LTO compression algorithm. `measure_options` returns the
option payload size including its terminator. `write_options` checks both
buffer capacities before writing. The header records the compression
algorithm used for other streams. Both of these payloads are uncompressed.

The supported input is a subset of valid, joined C switches for little-endian
AArch64 Linux LP64. It includes LTO, PIC/PIE, optimization, debug levels,
Armv8/Armv9 architecture, tuning, selected code generation flags, warning
promotion, parameters and comma-separated assembler switches. The device
applies defaults, removes superseded flags, orders groups and escapes each
word. The caller validates option values and omits input/output arguments.
Unrecognized switches, split arguments and disabled LTO fail serialization.
See `opts::select` for the supported spellings.

Run `python3 tests/aarch64/test_lto_options.py -v` for the CPU harness.
With AArch64 GCC 16 installed, it feeds the same switches independently to
the writer and the reference compiler and compares both complete sections.
The writer receives no object data. Set `AARCH64_GCC` to select the compiler.

These serializers remain isolated from object generation. gpucc still lacks
the declaration stream, GIMPLE bodies, interprocedural summaries and other
LTO sections. The AArch64 driver still rejects `-flto` and `-ffat-lto-objects`.

## Selecting a complete thin archive

Run `archive-db` inside the original build environment to select a library
by its actual members. For example, from the Mesa build directory, run

```sh
python3 /gpucc/scripts/arm64_parity.py archive-db compile_commands.json \
    src/util/libmesa_util.a /tmp/utility-commands.json
python3 /gpucc/scripts/arm64_parity.py capture /tmp/utility-commands.json \
    /tmp/utility-inputs --verify-reference
python3 /gpucc/scripts/arm64_parity.py check /tmp/utility-inputs /tmp/utility.jsonl \
    --source-db /tmp/utility-commands.json --gpucc /gpucc/build/gpucc \
    --match-elf --repeat 3 --objects /tmp/utility-objects
```

This uses GNU `ar t` on an absolute archive path and matches full object
paths to explicit `-c` and `-o` commands. The new database follows archive
order and retains other languages. New captures send `.cc`, `.cpp`, `.cxx`
and `.C` inputs to the [C++17 subset](../README.md). Capture preserves
the suffix, `-std=c++17` or `-std=gnu++17`, and `-flifetime-dse=1`.
Unsupported active syntax results in a compiler rejection. Older manifests
with `unsupported-language` entries require a fresh capture to exercise
the C++ frontend.
Selection fails on duplicate paths, missing or ambiguous commands, empty
archives and ordinary archives that store member contents. The check
compares individual objects. Archive metadata and the final link require
separate verification.

## Linux math at EL1

The Linux math check uses the eight C objects in an arm64
`lib/math/built-in.a` for the tested kernel configuration. Run
`archive-db`, `capture --verify-reference` and the source-mode check
above with the kernel compilation database and archive, preserving any
`--ccache-base-dir` setting used by the build. Pass the capture directory,
report and saved candidates to the runtime check.

```sh
python3 scripts/arm64_linux_math.py /tmp/math-inputs /tmp/math.jsonl /tmp/math-objects
```

Use trusted objects only. This test enables native QEMU semihosting for
console output and exit. It requires the GNU arm64 cross toolchain,
its libgcc and `qemu-system-aarch64`. The test provides a private EL1
stack and task page for kernel code reading the stack guard via
`sp_el0`. It expects stable source builds, successful reference controls
and matching file hashes, and rejects skipped options. A temporary
reference link renames the definitions so that both implementations can
run in one image. Each receives the same 65,536 input pairs. Additional
arithmetic checks cover division and integer square root. A pass does
not override a difference in the original whole-object comparison or
test a full kernel boot.

## Interpreting compiler options

The GPU invocation preserves the order of the recorded options it replays.
For example, some ARM64 startup code sets `-fno-PIE` and then overrides it
with `-fpie`. The comparison includes that override. Macro path mappings
are already reflected in the preprocessed source.

New captures record `unreplayed_flags` for language, optimization, target
and code-generation options omitted from the GPU invocation. The checker
summarizes them by compiler and fails the overall check if any are present,
even if an individual object matches. Source mode also lists the selected warning
options passed to gpucc in `diagnostics`. The `unreplayed_errors` field
tracks remaining `-Werror` and `-Werror=...` options and blocks acceptance
if any were skipped. Likewise `unreplayed_warnings` lists other omitted
warning options. A supported `--warning-suppression-mappings=FILE` is
read from the source build environment during replay. Keep the mapping
file and its path available for each check. Source mode replays `-Wall`, `-Wextra` and `-Wunused` with
[gpucc’s current group coverage](arm64-diagnostics.md). The driver checks
apply only to the command gpucc actually receives, so the report fails
if flags were skipped even when the reduced command passes all checks.
Preprocessed mode omits these checks. For successful invocations, the report
keeps the first run's ARM64 warning count and up to 16 warning lines if
present on stderr. Source mode replays supported diagnostic formatting
options and removes ANSI colors in the report. Unknown diagnostic options
block acceptance. Neither mode compares warning text or dependency files.
Re-capture after changing the supported options. Matching a command-line
spelling does not imply identical optimization passes.

The `payloads` field compares nonempty allocated program sections by name
and content, preserving repeated section names. It groups executable code,
read-only data, writable data and zero-fill storage (BSS sizes). An absent
group has no sections in either object. A null result means the section
tables could not be compared. These diagnostics omit symbols, relocations
and layout metadata. Only a complete file comparison can yield `exact`.

## Checking the original source

To exercise gpucc preprocessing, run the check inside the same build tree and
mount namespace used to create the capture. The paths, generated headers,
sysroot and compiler database must still be available. Use an unchanged tree
and a fresh output path.

```sh
python3 scripts/arm64_parity.py check /tmp/arm-inputs /tmp/source-results.jsonl \
    --gpucc ./build/gpucc --source-db /path/to/compile_commands.json
```

This mode checks the command hash and target options, enters the recorded
working directory, and feeds the original C file, include paths, defines,
forced headers and prefix mappings to gpucc. It records the source hash.
It uses gpucc's target headers and predefined macros, which may differ from
the reference compiler's. It leaves build objects and dependency files alone.
The capture still supplies the reference and the size used by `--max-bytes`.
A source hash covers the main file only. Re-capture after changing a header
or the compiler options.

Use `--ids 10 52 97` to select zero-based database indices in either mode.
Other ready inputs remain in the report with status `not-run`, and an
incomplete run exits nonzero. The `mode` field distinguishes `source` from
`preprocessed` inputs. Compare diagnostics from both modes to isolate
preprocessing failures.

Pass `--objects /tmp/gpu-objects` to retain candidates for disassembly or
runtime tests. The directory must be new. Each file is named by database
index, such as `52.o`. Only valid AArch64 candidates identical across the
requested runs are retained. This includes candidates marked `different`.
Check the report and the candidate hash before using an object.

## Capturing builds that use ccache

If the reference build uses ccache with a nonempty `base_dir`, pass the same
absolute directory to `capture --ccache-base-dir DIR`. The original command
hash is retained. The capture also hashes the effective command after
rewriting absolute source and include paths under that directory relative
to the working directory. This affects `__FILE__` and strings in kernel
diagnostic tables. Source mode repeats the transformation and maps gpucc's
absolute VFS paths to the same relative spellings.

Use this setting for databases with a consistent base directory. The
checker does not reproduce every wrapper transformation. Verify the spelling
by recompiling representative reference objects in a separate output path
and comparing them to the originals before interpreting a difference.

Add `--verify-reference` to `capture` to recompile each eligible C file
twice with the recorded reference compiler. Each attempt writes to a
fresh temporary path with dependency generation disabled. The manifest
keeps the original object as the baseline and records both hashes in
`reference_control`. A reference that fails to compile, changes across
runs or consistently differs from the baseline prevents acceptance.
The GPU comparison still runs so its own stability remains visible.

## Diagnosing link failures

For each stable object, `symbols` lists missing and extra global or weak
definitions, changes to their type, binding, visibility or data size, and
added or removed undefined names. The `changed_tls_imports` list identifies
undefined symbols that switch between ordinary and thread-local storage.
The Mesa runtime checker rejects these even when the names agree. Check `missing` for code lost during
preprocessing and `added_undefined` for unexpected library calls or
compile-time assertions left in the output. A null result means a symbol
table was unavailable or unsupported. Matching names cannot establish ABI
or byte parity. The original file comparison determines the result.

## Comparing ELF layout

Add `--match-elf` to `check` to exercise the experimental
GPU ELF writer. This selects `--elf-layout=llvm` for Clang or
`--elf-layout=gnu` for GCC. It sets `--elf-ident` from the recorded compiler
version string. For example, a Clang capture uses its version line as the
producer comment. Both values appear in the JSON report. The default
driver identification for either layout is `gpucc`.

This option is for reproducibility testing. Keep the report with any
retained objects, since the producer comment may identify the reference
compiler. The compiler receives no reference bytes. The gate still
compares every byte, including the comment, padding, symbol names and
relocations. Inspect `payloads` to distinguish objects containing machine
code, data-only objects and empty translation units.

The GNU layout enables unwind tables by default. Explicit unwind flags
override that default. It supports a compact CIE and frameless FDEs for
optimized sibling calls, with an AArch64 JUMP26 relocation for each
direct tail branch. Use `GPUCC_DUMP_A64_IR=0` to print the first job's
post-allocation IR to stderr. Job indices are zero-based.

In optimized GNU layout with `-fdata-sections`, separate array constants
use target alignment and reverse definition order, including definitions
with earlier extern declarations. The writer preserves explicit alignment. For a read-only PIC table that points only to local
objects it uses `.data.rel.ro.local.*`. It can resolve absolute 64-bit
references to individual constant arrays through their section symbols.
The relocation addends remain intact for these array references.
Writable PIC tables with local references use `.data.rel.local.*`.

In this mode ordinary function-local statics use the declared identifier
and a translation-unit suffix assigned in reverse declaration order.
A direct return of their address can use a frameless ADRP/ADD pair.
With `-ffunction-sections`, tables of private function pointers use field
offset order for disjoint ABS64 relocations. For callbacks with one direct
external call each, the writer visits distinct targets in reverse first-use
order per table and moves their unwind records with them. More complex
control flow and multiple statics per function can differ from GCC's
traversal. Run `tests/aarch64/local-statics.sh` for CPU-only comparisons
against GNU AArch64 objects.

File-scope array compound literals used as pointers get separate local
objects. Each object keeps its own initializer and relocations. In the
optimized GNU layout an anonymous scalar array gets word alignment even
when a named array of the same type would get vector alignment. Run
`tests/aarch64/compound.sh` for nested, writable and offset references.

In optimized GNU layout, a data-only object with up to 4,096 absolute
pointers to anonymous narrow string literals can use `.rodata.str1.8`.
The writer checks that each input string is referenced at its beginning
and that the strings account for every byte of the pool. It sorts pointers
by section and destination offset, merges identical strings, aligns each
string to eight bytes and adjusts the relocation addends. Interior pointers,
embedded NULs and mixed relocation kinds keep the original layout. Run
`tests/aarch64/literals.sh` for checks of both paths.

With LLVM layout and `-fpatchable-function-entry=4,2`, the writer splits
the primary text section's patch table into link-order sections, one per
function. Each site gets a local label and its own absolute relocation.
The patch records do not make the text section address-significant.
The extra sections and symbols count against the limits below.

The declaration pass reserves extra space for dense headers in small
ARM64 batches. Allocation failures in declaration or static storage
pools can prevent object emission. Run `tests/aarch64/capacity.sh` to
exercise symbol and data pool exhaustion. Batches of up to 16 translation
units can use up to 65,534 macro history entries per unit, including
predefined macros. Saved precompiled headers retain the smaller capacity
needed by larger batches. `tests/aarch64/macro-capacity.sh` checks both
sides of this limit.

The ARM64 backend supports up to 2,048 custom sections and 2,048 custom
data items per translation unit. Run `tests/aarch64/section-capacity.sh`
to check every relocation at that limit and rejection above it.
The layout writer rejects inputs with more than 4,220 incoming sections
or with a symbol count plus
twice the input section count above 16,376. The layout stage reuses
up to 16 GPU workspaces across a batch. Each output has room for twice
the original object size plus 8 KiB. It does not reproduce optimization,
instruction scheduling, compiler-specific unwind choices or LTO. LLVM
address significance is based on relocations and data objects with an
explicit `used` attribute. Use `-fno-addrsig` to omit that table.

## Executable smoke test

Run `GPUCC=./build/gpucc tests/aarch64/byte-parity.sh` on a CUDA host
with Clang and `aarch64-linux-gnu-gcc` on the path. The test compiles a
bit-field expression, leading and trailing zero counts through inline
helpers, two patchable functions, two floating-point wrappers, aligned arrays, pointers to static
tables, anonymous arrays, a table of duplicate string literals and a generated source with 9,001 enumerators and two arrays
of records containing strings. It captures two
additional reference builds and compares three GPU builds of each input
from source. It prints the JSON records, including both compiler versions
and requested producer comments. Unbranded GCC's `(GCC)` version prefix
maps to the `(GNU)` prefix used in its object files.

This check is separate from the ABI tests because results depend on the
installed compiler and assembler versions. It intentionally fails on a
single changed byte.

Use the same runner with a broader Linux capture for FDT, CRC and compression
checks. Each suite selects its required objects by full kernel output
path. Other entries in the report can include unsupported languages.
Missing or duplicate required objects fail the check.

```sh
python3 scripts/arm64_linux_math.py /tmp/lib-inputs /tmp/lib.jsonl /tmp/lib-objects --suite fdt
python3 scripts/arm64_linux_math.py /tmp/lib-inputs /tmp/lib.jsonl /tmp/lib-objects --suite crc
python3 scripts/arm64_linux_math.py /tmp/lib-inputs /tmp/lib.jsonl /tmp/lib-objects --suite zlib
python3 scripts/arm64_linux_math.py /tmp/lib-inputs /tmp/lib.jsonl /tmp/lib-objects --suite lzo
python3 scripts/arm64_linux_math.py /tmp/lib-inputs /tmp/lib.jsonl /tmp/lib-objects --suite lz4
```

The FDT suite links the eight flattened device tree objects. It compares
128 trees with different property lengths, including node insertion and
deletion, in-place replacement, packing and invalid header diagnostics.

The CRC suite covers crc7, crc8, crc16 and crc-itu-t, including all
256 CRC8 polynomials in both bit orders. The zlib suite links deflate,
deftree, inffast, inflate and inftrees. It compares compressed bytes,
lengths, checksums and decoded data across six input sizes and four
compression levels. These tests exercise the selected library functions
in a freestanding harness with its own workspace and memory routines.

The `lzo` and `lz4` suites use the same three paths. Each checks 168
round trips across 14 input lengths and three data patterns. LZO covers
the standard and run-length encoders with both bounded and unbounded
output APIs. LZ4 uses four acceleration settings. The two implementations
must agree on the compressed length and every encoded byte. Both
decoders receive exactly the expected output capacity and must restore
the original data while preserving the byte immediately after the output.


### AArch64 C++ headers

The driver searches explicit include directories before the target
libstdc++ installation. It selects the newest numeric version with both
generic headers and AArch64 configuration headers in the cross toolchain
or Debian multiarch tree. Use `-nostdinc++` to disable this search, or
`-nostdinc` to disable all implicit includes. Resolving a header does
not imply support for its C++ syntax or library ABI.

## Replaying compatible source files together

Start with a small set of representative command IDs. Use the same capture
for the full comparison once the representative inputs pass. Each report
and output directory must be new.

```sh
python3 scripts/arm64_parity.py check /tmp/arm-inputs /tmp/pilot.jsonl \
    --source-db /path/to/compile_commands.json --gpucc ./build/gpucc \
    --match-elf --resident --source-batch-size 4 --repeat 3 --ids 0 1 2 3
```

Remove `--ids` to include all commands. A pilot reports other commands as
`not-run` and exits nonzero for incomplete coverage. Use `--resident` to
keep a private CUDA process alive across requests and repeats, or `--socket`
to select an existing daemon. For a cold-process stability check omit both
options and unset `GPUCC_DAEMON`.

For a kernel audit on Linux, add `--pin-resident` to `--resident`. The checker
hashes the running executable through procfs and pins every client request to
the private daemon PID. The driver checks the socket peer before sending a
request. A lost daemon aborts the run. Successful shutdown writes a
`report.jsonl.resident.json` receipt beside `report.jsonl`, binding the PID,
driver hash and report hash. Keep both files for `arm64_kernel_audit.py`.
Existing external sockets lack this evidence and remain ineligible.

`--source-batch-size N` groups up to N compatible C inputs with a common
working directory, toolchain, layout, include search and target options.
It defaults to one. Memory use increases with the number and size of
preprocessed inputs. A failed shared invocation records `batch-rejected`
for all members. Replay its `batch_ids` with size one to isolate failures.
Every object still needs its own reference and consistent repeated bytes.

For many inputs sharing large headers, use `--source-batch-size 64
--source-wave-size 4`. This sends up to 64 compatible sources to the driver
per request. The driver discovers headers and scans VFS directives once
for the request, then processes up to four translation units per GPU wave.
The shared VFS still scales with the inputs and their combined headers.
The default wave size is the whole batch. Each batched row records the
effective limit in `batch_wave_size`. The driver can reorder waves, so
`batch_index` identifies the input within the request, independent of
execution order. A failed wave rejects the shared invocation.

The driver accepts repeated `--input-define=INDEX:NAME[=VALUE]` arguments
for distinct Linux ARM64 C input paths. Indices start at zero in the
original input order. Definitions apply before forced includes, even when
a definition changes which header gets included. Use a shared `-D` for
`__KERNEL__` and function-like macros.

When ccache rewrites absolute inputs, the checker shares the common prefix
of the generated file maps and passes each remaining map with
`--input-macro-prefix-map=INDEX:OLD=NEW`. This lets sources from different
directories share a request. Explicit compiler maps must still match.
The driver checks private maps in reverse order before shared maps for
each `__FILE__` expansion, including in forced and shared headers. The
index follows the same rules as `--input-define`. Include lookup and
dependency output use the original paths.

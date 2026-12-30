<p align="center">
  <img src="assets/banner.png" alt="gpucc — compiling C at shader speed" width="100%">
</p>

<p align="center">
  <strong>An experimental C99 / GNU-C compiler that runs its entire pipeline on an NVIDIA GPU.</strong>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT License"></a>
</p>

<p align="center">
  <a href="docs/architecture.md">Architecture</a> &middot;
  <a href="docs/benchmarks.md">Benchmarks</a> &middot;
  <a href="docs/linux-kernel.md">Linux Kernel Boot</a> &middot;
  <a href="docs/daemon.md">Daemon Mode</a>
</p>

---

**`gpucc`** is an end-to-end C compiler written in CUDA where **preprocessing, lexing, structural indexing, type/declaration analysis, parsing, IR optimization, register allocation, x86-64 or experimental AArch64 code generation, and ELF64 `.o` emission** all execute directly on the GPU.

The host CPU does zero C parsing or codegen: it copies deduplicated source bytes to VRAM once, launches the CUDA compiler kernels, and writes the resulting ELF64 objects to disk.

### What It Compiles

Measured on an **NVIDIA RTX 3090** (warm daemon via `gpucc-client`) vs. **31-vCPU AMD EPYC 7H12** (`-j32`):

| Codebase | Files | LOC | `gpucc` (RTX 3090) | `gcc -j32` (EPYC) | Speedup | Verification |
|---|---:|---:|---:|---:|---:|---|
| **SQLite 3.47** (amalgamation) | 2 | 294K | **~0.06 s** | ~3.8 s (`-O0`) | **~61×** | Bit-identical SQL output |
| **FFmpeg 7.1** (pure C99) | 1,891 | 905K | **~0.21 s** | ~7.5 s (`-O0`) | **~35×** | Bit-exact `libavutil` / `swscale` |
| **Linux 6.12.6 UP** (`x86_64`) | 695 | 614K | **~0.24 s** | ~11.6 s (`-O2`) | **~47×** | Boots live in QEMU |
| **Linux 6.12.6 SMP** (`x86_64`) | 1,648 | 1.46M | **~0.56 s** | ~27.6 s (`-O2`) | **~49×** | Boots live in QEMU (`-smp 2`) |

Also verified bit-identical against `gcc -O2` on **zlib**, **Lua 5.4**, **zstd**, and **mbedTLS**. See [docs/benchmarks.md](docs/benchmarks.md) for cold-start numbers, per-stage timings, and generated binary performance.

> [!WARNING]
> **`gpucc` is an experimental, very early-stage implementation.** It was built as a proof of concept to explore compiling real-world C codebases on a GPU. Expect rough edges, incomplete language coverage, and breaking changes. Do not use it for production builds (unless you're in a hurry and need to compile a bootable Linux kernel within a second for whatever reason; who am I to judge).

---

## Quickstart

**Requirements**: Linux (`x86_64`), NVIDIA GPU, CUDA Toolkit (`nvcc`), and a host C compiler (`cc`/`gcc`) for linking.

```bash
# Build gpucc (auto-detects your GPU architecture via nvidia-smi)
make -j$(nproc)

# Run the C99, kernel-features, and inline-asm torture suites
make test

# Compile and link a C program directly
./build/gpucc hello.c -o hello && ./hello

# Compile a multi-file project into .o files with per-stage GPU profiling
./build/gpucc --profile --outdir /tmp/objs -Iinclude src/*.c
```

For sub-second repeat builds (avoiding ~150 ms CUDA startup), see [Daemon Mode](docs/daemon.md).

---

## Per-input macros for ARM64 Linux C builds

Use `--input-define=N:NAME[=VALUE]` to vary object-like macros within a batch. Inputs are numbered from zero in command-line order, after expanding file lists. Repeated definitions follow command-line order, including shared `-D` options. Each input sees its own definitions before processing any `-include` header.

```bash
./build/gpucc --target=aarch64-linux-gnu -c --outdir out -include config.h \
    --input-define=0:FEATURE=3 --input-define=1:FEATURE=7 a.c b.c
```

Use distinct input paths and keep `-D__KERNEL__` shared because it sets language defaults for the batch. Run `tests/aarch64/input-defines.sh` to compare batch objects against separate compilations.

## Experimental Windows ARM64 objects

Arch D can write an ordinary ARM64 COFF object on the GPU for a single small C input.

```bash
./build/gpucc --target=aarch64-w64-mingw32 -O3 -ffreestanding -c tests/aarch64/coff/fixture.c -o fixture.obj
llvm-readobj -h -r -s fixture.obj
```

The device writer consumes lowered instructions, symbols, data and relocations. It accepts selected frameless integer leaves, simple floating-point tail calls at `-O3`, scalar globals and pointers. It also supports an optimized direct `int(void)` call returning the result unchanged or adjusted by a small immediate. The writer verifies the entire call sequence and emits `.pdata` and `.xdata` for its frame. Code and data use `BRANCH26` and `ADDR64`. Unwind records use `ADDR32NB`. The limits are 8,192 tokens, 64 functions, 256 symbols, 256 initializer relocations, 32 KiB per section and 128 KiB per object.

With `-ffunction-sections`, each live function has its own four-byte-aligned, no-duplicates COMDAT. MSVC targets use repeated `.text` names and MinGW targets use `.text$function`. The writer checks every instruction against the frameless sequences below, including direct tail branches. Ordinary data sections and references to function addresses are supported. Framed functions require associative unwind sections and are rejected in this mode. `-fno-function-sections` restores shared text. The last switch wins. `-fdata-sections` remains unsupported.

For `--target=aarch64-windows` and the explicit MSVC targets, `-fasync-exceptions` requires a verified unwind path at every instruction. A frameless function must end in a return or a direct tail branch, optionally preceded by one supported constant move. The verifier also recognizes a scalar `fabs` or `fneg` on `s0` or `d0` before a return. This does not extend the frontend or instruction selector. The direct call frames described above also qualify. Other instruction sequences fail compilation. This option leaves C predefines unchanged. SEH handlers (`__try`, `__except`, `__finally`, `__leave`) remain unsupported. GNU Windows targets reject the option.

Explicit `-gdwarf-4` (including `-gdwarf-4 -g`) supports one external `int` function taking `void` or one named `int` parameter. Return the parameter unchanged or return an unsuffixed decimal constant from 0 through 65535. Use spaces, tabs and LF newlines. The source must be under 32 KiB with an absolute VFS path of at most 4096 bytes. Comments, directives, expanded spellings that differ from the source, and additional declarations are rejected. The device verifies the instructions and writes DWARF 4 compile-unit, function, parameter, signed integer type and statement records. If a constant move overwrites W0, a location list describes the parameter using W0 before the move and its entry value at the return. `SECREL` and `ADDR64` relocations keep the section references and function addresses valid after linking, including with `-ffunction-sections`. Bare `-g` is unsupported. `-g0` disables debug output. CodeView and PDB generation are unavailable.

In compile-only mode the Windows driver accepts `-fuse-ld=lld` without starting a linker.
The supported COFF operations already use conservative aliasing and accept `-fno-strict-aliasing`.
With `-ffp-exception-behavior=maytrap`, the writer accepts only the verified leaf forms and direct integer call frames described above. Other instruction sequences fail explicitly.

The COFF path uses the ARM64 warning checks, including `-Wall`, `-Wextra` and per-check severity controls such as `-Werror=unused-parameter`. Unknown warning names and blanket `-Werror` are rejected.

Use up to 1,024 object-like `-D` definitions, including `-DFEATURE` (value 1), `-DAPI=` (empty) and `-DVERSION=0x700`. An explicit nonempty value can be a single identifier, a narrow string literal or an unsuffixed decimal or hexadecimal integer from 0 through 2,147,483,647. With `-DLEVEL=LEVEL_2`, the preprocessor looks up `LEVEL_2` each time it expands `LEVEL`, so a header can define or change its value.

To pass a string from the shell, keep the double quotes in the argument, as in `'-DLABEL="build 1"'`. Only one unprefixed string is supported, with printable ASCII contents and no backslashes, embedded double quotes or consecutive question marks.

Expanded tokens still have to satisfy the COFF subset. The driver rejects octal literals, expressions, function-like macros and special names such as `__KERNEL__` and `__LINE__` on the command line.

Use `-UNAME` or `-U NAME` to remove a predefined macro or an earlier definition. The driver applies `-D` and `-U` in command-line order after target defaults, even when options precede `--target`. For example, `-DLEVEL=1 -ULEVEL -DLEVEL=2` leaves `LEVEL` defined as 2. The 1,024-option limit counts both switches, including repeated names.

This is a restricted C subset with no system include paths. ARM64EC, other stack frames, aggregates, variadic functions, TLS, attributes, assembly, identifiers starting with an underscore and all `long` declarations are outside the subset. The shared frontend still uses LP64 internally. Unsupported options and object records fail compilation. There is no host compiler or assembler fallback.

Run `tests/aarch64/coff.sh` to check synthetic compiler records on the CPU against Clang and LLD. Pass `./build/gpucc` as its argument to also exercise compilation and rejection cases on a CUDA machine.

## Experimental Linux AArch64 target

On an x86-64 CUDA host, Arch D can emit little-endian AArch64 ELF64 objects directly on the GPU. Use the AArch64 GNU toolchain for linking and QEMU user mode for testing.

```bash
./build/gpucc --target=aarch64-linux-gnu -c hello.c -o hello.o
./build/gpucc --target=arm64 -static hello.c -o hello
qemu-aarch64-static ./hello
make test-aarch64
```

The default target remains x86-64. The ARM64 target uses LP64, unsigned plain char by default, and headers under `/usr/aarch64-linux-gnu/include`. On Debian multiarch systems, the driver also searches `/usr/include/aarch64-linux-gnu` and then `/usr/include` when the target directory is present. Use `-nostdinc` and `-I` to supply a different header tree. The driver invokes `aarch64-linux-gnu-gcc` for the link step. Tests also use Clang, `aarch64-linux-gnu-readelf` and a static cross libc.

The [CUDA emitter](src/gpu_aarch64.cuh) supports the scalar part of AAPCS64, including stack arguments, indirect calls, 32/64-bit floating point, and integer code with `-mgeneral-regs-only`. It emits direct, GOT, call and initializer relocations. It disables the x86 assembler, identical-code folding, lean parser and multi-PCH paths.

ARM64 also accepts one experimental C++17 input at a time. Use `.cc`, `.cpp`, `.cxx`, `.C` or `-x c++`. The default dialect is `gnu++17`. Both `-std=c++17` and `-std=gnu++17` define `__cplusplus=201703L` and omit `__STDC_VERSION__`. Only the strict dialect defines `__STRICT_ANSI__`. Preprocessing with `-E -P` preserves the linkage declarations and `#pragma GCC visibility` directives. C++ accepts up to 32 balanced visibility pushes with `default`, `hidden` or `protected` and applies them to externally linked declarations.

The GPU accepts empty units, `extern "C"` wrappers and non-overloaded global C++ functions with external or internal linkage. One level of named namespaces supports scalar typedefs, functions, qualified calls and reopening a namespace. The declarations `using ::Name;`, `using ::Other::Name;` and `using Other::Name;` import scalar and record typedefs and functions. Relative qualifiers check the current namespace first. Repeated imports in a reopened namespace preserve the original declaration and overload set. Imported record typedefs preserve tag and record identity for pointer access, complete-record layout queries and by-value C calls. Namespace definitions may appear inside `extern "C++"` blocks and apply a GNU visibility attribute to declarations in that definition. Inline namespaces can declare a GNU ABI tag and later reopen for class template forward declarations. Names and tags are checked on reopening. The device frontend uses Itanium names for C++ calls and definitions, preserving distinctions such as `char` versus `signed char` and `long` versus `long long`. It accepts `void`, `bool`, integer types through `long long`, `wchar_t`, `char16_t`, `char32_t`, `float`, `double` and scalar typedefs. Signed and unsigned `int` typedefs accept GNU `mode` attributes for `QI`, `HI`, `SI`, `DI` and `word`. C++ signatures support pointers to these builtins, including pointee const and repeated pointer types. Nested `extern "C"` and `extern "C++"` blocks control linkage. Static functions in a C linkage block use GCC’s unmangled local names. Clang mangles those local names. The frontend distinguishes `decltype(nullptr)` from ordinary pointer types and accepts `nullptr` for pointer returns and single null-pointer-type arguments. A matching definition inherits a prior C linkage declaration. C wrappers can also use pointers to opaque types. The zero-argument `int main()` keeps its unmangled name.

Prototypes can use `noexcept` and GNU assembly labels containing plain identifiers. An empty always-inline `void` definition with no parameters can overload a previously declared C++ function taking one or more arguments. A pair of C++ overloads can share an assembly label when only the first parameter and return type change from a pointer to a pointer to const. This subset accepts one to three parameters and direct calls with simple scalar arguments. It rejects calls that would discard the selected result's pointee const. For these overloads, `extern inline` definitions with GNU inline and always-inline attributes can forward all parameters unchanged to an equivalent overload pair or a matching libc search builtin. The GPU keeps the private inline bodies and substitutes the verified target at direct call sites. A zero-argument `extern "C++"` noreturn, always-inline helper can forward to a block-scope noreturn function prototype when both functions are `void` and `noexcept`. The prototype stays hidden from namespace lookup. For ordinary GNU `extern inline` definitions with a matching C prototype, the frontend keeps the external declaration and binds later direct calls to a private copy of the body. A nonthrowing conversion wrapper can call a matching nonthrowing C prototype with the original string pointer and a typed null output pointer. Integer conversions also require a radix literal. Floating conversions require identical `float` or `double` results. The frontend verifies the output pointer contract and preserves any explicit narrowing cast. Definitions with recursive calls or prior calls are rejected.

Namespace-scope inline overloads can wrap the matching compiler absolute-value builtin for `int`, `long`, `long long`, `float`, `double` and `long double`. Each definition must return the builtin applied directly to its sole parameter. The overload set can include a global unary function imported with `using`. Direct calls with a named scalar argument select an exact match before an integral or floating-point promotion. Calls requiring other conversions or a different result type are rejected.

AArch64 ELF also accepts a signed `__int128` overload with the body `return x >= 0 ? x : -x;`. Both the result and the sole parameter must be spelled `__int128`. A wrapper can return that expression or an exact call such as `std::abs(x)`. The [CPU and QEMU test](tests/aarch64/intabs.sh) checks both halves of the argument and result, including borrow across the 64-bit boundary. The mathematical absolute value of the most negative input is outside the signed range.

Empty scoped enums and their opaque declarations support `enum class` or `enum struct`, with the default `int` base or an explicit integer type from `char` through `unsigned long long`. The frontend checks the underlying type on every redeclaration and rejects duplicate definitions. Scoped enums retain their identity for lookup and use the underlying layout in record fields, array bounds, `sizeof` and `alignof`. Scoped enumerators and general value conversions remain unsupported.

Global `extern` arrays require a fixed positive bound. Repeated declarations must agree on element type, bound and language linkage. Direct reads can select an element with a checked literal or named integer index, or return a pointer to the first element. The frontend preserves pointee const and checks `sizeof` on arrays and their elements. Fixed-array typedefs retain their full layout in record fields, `sizeof` and `alignof` queries.

Signed and unsigned `__int128` typedefs support layout queries and record fields, including fixed arrays. An explicit GNU `aligned` attribute on these integers must preserve their natural 16-byte alignment. These typedefs are unavailable to general expression and function signature lowering. Complete struct and union definitions can end with a typedef name followed by GNU `aligned` or `__aligned__`, bare or with the literal 16. The alias has 16-byte alignment and retains the original record size. It supports layout queries, embedded fields and pointers. Arrays of these aliases and by-value calls remain unsupported. Header records also accept unnamed `int` and `unsigned int` bit-fields of width 1 through 32. Named function-pointer fields preserve their complete scalar signatures for record layout. Calls through these fields remain unsupported.

Named namespaces and reopened inline namespaces can forward-declare a class with `class` or `struct`. Repeated declarations must belong to the same namespace. Until the type is complete, the frontend accepts queries such as `sizeof(space::Item*)` and rejects queries on the object itself.

Namespace-scope class template forward declarations accept one to three named or unnamed type parameters. Unary templates can declare explicit specializations for `void` and unqualified integral types. Trailing type parameters may default to a unary class template applied to the first parameter. A typedef such as `typedef Buffer<char> Text;` requires defaults for every omitted argument. Repeated typedefs must refer to the same template and canonical argument. Layout queries accept `sizeof(Text*)` and `alignof(Text*)`. These forward declarations do not supply a complete type.

Global `inline __attribute__((always_inline))` functions returning a single nonnegative `int` literal support direct empty-argument calls. The frontend substitutes the result in parentheses and emits no out-of-line body. Constant-expression use, address-taking and overloads are unsupported.

Simple wrappers can forward up to three named integer or pointer arguments in order to a declared C function or a checked forwarding wrapper. The result must be a matching integer or `void *`. A `void` wrapper can discard an integer result and supply a null second pointer. An optional `if` guard must call a previously checked inline function returning a nonzero integer literal. A guarded integer return also requires an `else` returning a signed integer literal. Optimized calls can substitute an explicit GNU inline equality comparison of two matching integers.

Callback wrappers support an integer output pointer followed by a `void (*)(void)` or `void (*)(void *)` callback. A three-parameter form forwards a `void *(*)(void *)` callback and a context pointer after the output pointer, inserting a GNU null pointer as the second argument of the C call. A C wrapper can return these inline calls using its named parameters in order. Other callback expressions and conversions are rejected.

Global nonvirtual classes can expose their layout through `sizeof` and `alignof`. Private fields may be `int`, `void *` or `void (*)(void *)`. A single public section can define one constructor with member initializers, a destructor and unoverloaded inline void methods. Checked statements include assignments, single-statement `if` conditions, callback invocations and calls to previously declared C functions. The declaration pass computes the record layout from the original fields. Creating objects or calling methods of these classes remains unsupported, so the inline methods require no emitted functions.

One-parameter value classes can store a private signed offset and a state of the template parameter type. The offset typedef must name `int`, `long` or `long long`. The frontend checks each constructor, defaulted special member, accessor, conversion and operator body. A typedef with a single-token integral or complete record argument creates a concrete two-field record. Equivalent typedefs share its identity. Qualified local declarations support zero or scalar construction, offset updates, addition, subtraction, distance and comparisons. Scalar states support a getter and setter. General class bodies, record state access and passing class values across function boundaries remain unsupported.

A namespace can define a one-parameter type trait with an empty primary `struct`. Explicit integral specializations must define the same nested alias for one scoped enum. A partial specialization can remove `const`, `volatile` or both through public inheritance from the unqualified trait. Alias templates of the form `template<class T> using Key = typename Map<T>::result;` select that enum for record fields and layout queries. Missing specializations, ambiguous qualifier matches and new specializations after the first use are rejected.

For scoped enums backed by `unsigned char` or `unsigned short`, the frontend can instantiate checked, always-inline `constexpr` shift operator templates with a trait alias as the result. The definition must promote to `unsigned`, shift by the integral parameter and narrow back to the enum. A direct expression such as `(unsigned)((N::Unit)x << n)` requires an input of the underlying type, an enabled count type and an unsigned result. Constant assertions accept nonnegative `int` literals and counts below 32.

The same scoped enums can define always-inline `constexpr` operators for `|`, `&`, `^` and `~`. The frontend checks the exact operand types, promotions and narrowing conversions. A single initialized local can use `|=`, `&=`, `^=`, `<<=` and `>>=` when the declared operator assigns the matching value operation to its left operand and returns that operand by reference. The reference result can be discarded or read immediately as `unsigned`. Compound shifts explicitly promote to unsigned before each update.

A `[[nodiscard,__gnu__::__always_inline__]]` conversion template can return `T(value)` from a `constexpr T` function taking the scoped enum through its trait alias. Direct calls such as `N::unpack<unsigned>((N::Unit)x)` require an explicit, enabled integral type and an operand of the exact storage type. A returned result must match the wrapper’s return type. A `static_assert` can compare a conversion of a nonnegative literal to a nonnegative `int` literal when the result is representable and independent of plain `char` signedness. Discarding a result warns by default. Explicit casts to `void` suppress the warning. The driver supports `-Wunused-result`, `-Wno-unused-result`, `-Werror=unused-result` and `-Wno-error=unused-result` for these calls.

Direct calls to functions declared with GNU `__attribute__((deprecated))` or `__attribute__((__deprecated__))` warn by default. The diagnostic follows namespace imports and redeclarations, and reports the preprocessed line. Use `-Wdeprecated-declarations`, `-Wno-deprecated-declarations`, `-Werror=deprecated-declarations` or `-Wno-error=deprecated-declarations` independently of `-Wunused-result`. A message can contain up to 255 printable ASCII bytes across adjacent ordinary string literals, including escaped quotes, backslashes and question marks. The latest explicit message survives a plain redeclaration. An assembly redirect preserves the source name in diagnostics and binds the call to the target symbol. Deprecated types and deprecation on an overload pair sharing an assembly label remain unsupported.

One-dimensional array parameters in C++ signatures adjust to pointers before mangling. For example, `char *const v[]` and `char *const *v` declare the same parameter type. Direct calls to these functions accept up to three named arguments of matching types. C-linkage prototypes also accept arrays of pointers. Definitions using C-linkage array syntax and calls through unsized C-linkage array declarations remain unsupported.

Global unscoped enums support up to 4096 enumerators per unit with signed 32-bit values. Initializers support integer literals, previous enumerators, unary signs, parentheses and `+`, `-`, `*`, `/`, `%`, `<<`, `>>`. Shifts require a nonnegative left operand and a count from 0 through 31. Each expression allows 32 operands and eight levels of parentheses. Each intermediate result must fit a signed 32-bit integer. Arithmetic involving unsigned initializers in the current enum must remain nonnegative and cannot use unary minus. Record fields, fixed array bounds and layout queries accept explicit enum tags and typedefs. Integer functions can return an enumerator directly. C-linkage functions can switch on a named enum followed by up to two integer parameters. This subset checks up to 256 case labels by value, requires a default and accepts stacked labels with enum or integral returns.

A global inline function template can take one unscoped enum as a non-type parameter. Its body must compare that parameter with an enumerator of the same enum using `==` or `!=` and return one of two previously defined unary calls. Both branches must forward the integer parameter unchanged with matching parameter and result types. An explicit call such as `choose<ModeA>(x)` resolves by enum value, including aliases, and calls the selected function directly. Taking the address of a specialization and deducing template arguments remain unsupported.

A GNU inline `noexcept` wrapper can use `__builtin_constant_p` and inclusive ASCII bounds to choose between a cast and an external call. The frontend checks every parameter read, both integer signatures and the exact assembly redirect. Direct calls can pass an unmodified input parameter, a nonnegative `int` literal or a simple ASCII character literal. With optimization enabled, in-range literals fold to the result type. Other optimized calls require a nonthrowing redirect because the backend cannot yet emit a terminate landing pad. At `-O0` the call uses the original external declaration.

A GNU inline decoder can test a record-state pointer against `__null` and forward an input string and length to either of two `noexcept` functions. The non-null branch passes a null wide-character output pointer and the original state. The other passes a null state. The frontend checks record identity and pointer contracts, including later declarations. Optimized direct calls substitute the conditional only for simple parameter reads. Unoptimized calls retain the external wrapper.

C linkage blocks can contain ordinary `extern` declarations and nonthrowing C function prototypes. Header support includes tagged and anonymous records, function typedefs for callback pointers, named `int` bit-fields, GNU `__extension__` fields, embedded complete records and fixed arrays with bounds computed from integer literals and scalar `sizeof` expressions. Bounds allow parentheses and the four basic arithmetic operations with nonnegative intermediate results through 65535. A C wrapper can forward complete record parameters by value to a directly declared function with up to three arguments. The records must have the same typedef identity, including aliases. C wrappers also support by-value `va_list` forwarding. C prototypes can declare record returns, unsized array parameters, variadic tails and checked format attributes. The attribute names `format` and `__format__` accept both plain and double-underscore spellings of `printf` and `scanf`. The format position must name a character pointer. The next index must be the first variadic argument or zero for a fixed prototype. Callback pointer parameters support direct declarators and typedefs in C prototypes and explicitly assembly-labeled C++ prototypes. A narrow C-linkage subset also supports comparison loops and wrappers that forward all arguments unchanged. These use two read-only pointers, two unsigned long sizes and a typedef for a comparator accepting two read-only pointers and returning `int`. The frontend checks byte-pointer arithmetic, initialization before use and a final unsigned right shift that reduces the loop count. Other callback definitions and calls are rejected. Allocation size and alignment attributes require valid integral argument positions and a pointer result. A GNU deallocator attribute can pair distinct typedefs for pointers to the same struct or union tag. Direct calls through such pairs require matching return and argument types and simple named arguments. The frontend rejects discarded direct calls with `__warn_unused_result__` and returning definitions after a `__noreturn__` prototype. C++ calls and definitions with variadic tails remain unsupported. For a record return, a namespace inline `noexcept` overload can forward two identical signed integer parameters to a nonthrowing C prototype. The record must contain exactly two ordinary fields of that same type (`int`, `long` or `long long`). A C wrapper can return an exact call to the inline overload or to a distinct imported C overload. Both forwarding steps require the original arguments in order and an identical result record. A second inline form constructs a local record, assigns the signed quotient and remainder of the two parameters to its fields in declaration order, and returns it. A namespace can import a single such overload into an existing set with distinct parameter types. Other record-returning calls and definitions remain unsupported. Namespace-scope `thread_local` definitions support zero initialization or integer constants and include uninitialized function pointers. Imported C++ thread locals and dynamic initialization still fail. Run `tests/aarch64/cxx-wide-tls.sh` for the default and short `wchar_t` ABIs and a multithreaded TLS check.

Complete tagged structs and unions can appear in array parameters of C prototypes. The adjusted type is a pointer to the tagged element. Unused external C prototypes returning `int` may carry GNU `returns_twice`, including an assembly label. Calls, definitions, redeclarations and other function declarations with the same linker name are rejected until the backend supports the second return.

Unsized GNU `access(none, position)` on a C prototype requires an object pointer without implying a non-null argument. A size operand or a mix of `none` and memory access modes on one function remains unsupported.

The C++ preprocessor reports `__has_builtin(__builtin_is_constant_evaluated)` in conditional directives. A zero-argument `constexpr inline bool` helper with `noexcept` can return a boolean literal or `__builtin_is_constant_evaluated()`. Literal results are constant in both runtime and assertion contexts. The GPU evaluates the builtin and matching helper calls as true in top-level `static_assert` expressions and false in runtime expressions. Assertions also accept integer or boolean literals, a single negation and scalar size or alignment comparisons. Initializers that may require trial constant evaluation are rejected.

The frontend recognizes `__bf16` and the type of GNU decimal `bf16` literals inside `decltype` or `__decltype`. It retains bfloat16 type identity for aliases, layout queries, C++ prototypes and equality comparisons between two opaque bfloat16 pointer parameters. The same restrictions apply to `long double`, `_Float32`, `_Float64`, `_Float128`, `_Float32x` and `_Float64x`, which also support C linkage prototypes. The GPU distinguishes the three AArch64 binary128 types in C++ signatures. Volatile-qualified integer typedefs and declarations also support layout queries and pointer equality with the corresponding Itanium qualifiers. The unary `long double` exception below supports absolute value. Other scalar definitions, calls to these signatures, loads and arithmetic remain unsupported.

C++ bit operations include the 32-bit and LP64 forms of `__builtin_ffs`, `__builtin_clz`, `__builtin_ctz` and `__builtin_popcount`. The operand can be a matching integer or a single pointer load, optionally shifted or complemented. Mask helpers support indirect stores of integer constants or scan results, bitwise updates of unsigned words and a guarded early return after stores in a `void` function. An unsigned helper can test an integer against a small constant and return a mask expression or call a matching C-linkage unary function on each branch. A bounded `for` loop can walk the set bits of an unsigned word by assigning its first-set index in the condition, clearing its lowest set bit on each iteration and updating a separate accumulator. A counted loop can traverse unsigned words with a zero-based `unsigned` index and a strict upper bound. Its single assignment can copy, complement or combine corresponding elements with `&`, `|` or `^`. In-place shifts over an array can combine adjacent words in forward or reverse order after a zero-count guard. For a nonzero shift the caller must supply a nonempty array and a count smaller than the word width. A reverse loop requires the final array index to fit in `int`. A wrapper may first copy whole words in the same direction, zero the vacated elements and pass the remaining shift count to a matching three-argument function. The number of whole words moved must not exceed the length. Leading and trailing zero counts require a nonzero input.

An inclusive bit-range loop can test or update one 32-bit unsigned array word per iteration. The frontend checks the signed loop bounds, the minimum of the remaining word and range lengths, the index calculation and the matching increment. Mask expressions support conditionals, complements and bitwise updates. The caller must supply a valid nonnegative range ending below `INT_MAX` or an empty range whose first index exceeds its last.

An unsigned bit-field reader can combine the words containing the first and last bits of a field, with guards on the complementary shift and the full-width mask. A 64-bit wrapper can call the same reader twice, widening the second result before shifting it. Callers must supply a valid field of 1–32 bits for the reader or 1–64 bits for its wrapper, with a last bit that fits in `unsigned`.

Bit-array queries can accumulate an unsigned unary result over whole words and a masked partial word. Signed loops can scan in either direction, returning a boolean or a bit position from the first nonzero word. A reverse query can test a masked final word before scanning the rest. Lengths and bit limits must be nonnegative, and word counts and positions must fit the arithmetic and result types.

Bodies support calls to declared functions, simple return expressions, conditionals, `__builtin_expect`, integer and decimal floating-point constants, simple character literals and fixed local arrays. Tagged record pointers support access to direct `int` and `char *` fields, including byte loads and stores through post-incremented pointers. At global scope, `using N::name;` and `using ::N::name;` can re-export matching types and functions, including the supported unary and record-returning overloads visible at the declaration. Limits are 1,000 simultaneously visible names, 64 parameters, eight pointer or const layers per C++ parameter, 32 nested linkage blocks and 32 nested expression parentheses. Pointers to records in C++ signatures, references, general overload resolution, other templates, general nested namespaces, anonymous namespaces, general class definitions and C++ libraries are outside this subset. Unsupported active syntax fails before object emission. The pass shares the experimental C backend and does not implement full C++ type checking. Run `tests/aarch64/cxx-lowering.sh` for CPU-only lowering tests and `tests/aarch64/cxx.sh` for ABI and rejection tests.

The experimental [Rust frontend](src/gpu_rust.cuh) accepts one standalone `.rs` file or an input selected with `-x rust`. Use `./build/gpucc --target=aarch64-linux-gnu -O2 -c api.rs -o api.o` to produce an ARM64 ELF object. The GPU lexer reads the source without C preprocessing. A single device thread validates the entire token stream and lowers it in place before structural indexing and the existing Arch D backend.

```rust
#![no_std]
#[no_mangle]
pub extern "C" fn mix(x: u64, mask: u64) -> u64 {
    let bits = !x ^ mask;
    bits * 3
}
```

- For bare-metal Rust, use `--target=aarch64-unknown-none-softfloat` with `-c`. This selects strict alignment, general registers only, four-byte function alignment and static relocation. The backend checks the final instruction groups for every function, including optimized leaves. The same integer and pointer ABI restrictions apply on both targets.
- On the soft-float target, `-Zbranch-protection=pac-ret` signs saved return addresses, authenticates them on return and emits the ELF PAC property and Arm attributes. Use `-Cforce-frame-pointers=y` to keep frame records even for optimized leaves and the panic formatter. Use `-Copt-level=0` through `-Copt-level=3` for the corresponding gpucc optimization levels. The driver also accepts `-Cpanic=abort`, `-Cforce-unwind-tables=n`, `-Crelocation-model=static`, `-Zfunction-sections=n` and `-Zmerge-functions=disabled`. These objects have no unwind tables.
- Select `--edition=2018`, `--edition=2021` or `--edition=2024`. The 2021 and 2024 parsers require a space before the ABI string in `extern "C"`. The 2024 parser reserves `gen` and requires `#[unsafe(no_mangle)]` or `#[unsafe(export_name="...")]`. Without an explicit edition, gpucc retains its earlier restricted grammar.
- For a named soft-float object, use `--crate-type rlib --crate-name example --emit=obj=example.o`. This selects the single-unit Rust 1.100.1 LLVM ELF layout with v0 crate naming. Only object output is available. Requesting metadata, dep-info, an archive or another output through `--emit` fails the entire request before writing files.
- Require `#![no_std]`, optional scalar type aliases, constants and private constant functions, then 1–32 active exported definitions as above. Each C ABI function takes 0–8 named parameters. Use one type per C ABI function for all parameters and the result, chosen from `i32`, `u32`, `i64`, `u64`, `isize` and `usize`. The two pointer-sized types are 64 bits on this target and remain distinct from `i64` and `u64`.
- Use `#[no_mangle]` to export the Rust name or `#[export_name = "api_v2"]` to choose a different link symbol. Both accept the `#[unsafe(...)]` wrapper. An explicit symbol must be a plain, unescaped identifier following the same restrictions as function names. Active functions must have unique Rust names and unique link symbols.
- Use `#[cold]` to place a definition in executable `.text.unlikely.` with four-byte alignment. Use `#[inline(never)]` to prevent inlining. An exported function can return a direct call to an earlier active `#[inline(never)]` export if the callee's Rust and link names match and both functions have the same signature. Pass all parameters unchanged in order, with no local bindings. The backend checks for a direct call or tail branch to the named symbol before writing the object.
- A Rust ABI export with `#[track_caller]` uses `pub fn` or `pub const fn`, up to seven explicit `u32` parameters and a `u32` result. Return `core::panic::Location::caller().line()` or `core::panic::Location::caller().column()`, or forward to another tracked export under the direct-call rules above. The AArch64 caller supplies a trailing location pointer in the next argument register. The frontend passes it through unchanged on forwarding calls. A const wrapper requires a const target. Only runtime entry points are emitted for these exports. Calls from constant initializers, calls across the two ABIs and constructing new call-site locations are unsupported.
- A tracked export can instead take a single `&'static str` parameter. For example, `#[track_caller] #[no_mangle] pub const fn size(msg: &'static str) -> usize { msg.len() }` returns the byte length. The AArch64 Rust ABI passes the data pointer in `x0`, the length in `x1` and the caller location in `x2`. The same parameter supports a caller line or column result of type `u32`. A matching tracked wrapper forwards all three registers. Lowering rejects a call if expanding it would overwrite unread tokens, which can happen with repeated short wrappers. Other references, string literals as arguments and string returns are unsupported.
- A tracked export taking one `&'static str` can return `!` if its entire body is `panic!("{}", msg);`, where `msg` names that parameter. The final semicolon is optional. This emits a runtime call to `core::panicking::panic_fmt` with a single `Display` argument and the original caller location. Other panic forms, general diverging expressions, compile-time panic evaluation, unwinding and CFI are unsupported.
- Panic lowering requires a matching AArch64 Rust 1.100 core library with v0 symbols. For soft-float libraries, use `--sysroot=/dev/null -L./deps` with standalone `libcore.rmeta` and `libcompiler_builtins.rmeta` in that directory. The driver reads their version, target and crate headers to resolve the core ID. It does not validate the full dependency graph or ABI modifiers. With either target you can supply the ID directly using `--rust-core-1-100=Cs..._`. Use the exact `Cs..._` component of that library’s `_RNvNtCs..._4core9panicking9panic_fmt` symbol. The option selects the private formatting ABI tested with rustc 1.100.1 and `panic=abort`. For a directly supplied ID alone, the driver checks its syntax. Link against that same core and provide a Rust panic handler.
- Declare up to 32 aliases such as `type __count = usize;` and `pub type Count = __count;`. Each must name a supported scalar or an earlier alias. Signatures and constant declarations can use earlier aliases. Literal suffixes use the underlying primitive type, e.g. `1usize`.
- Declare up to 64 module constants such as `const TAG: u64 = 0x12;` and `pub const HEADER: u64 = TAG << 48 | 0x1_0000;`. Initializers accept literals and same-type constants, including forward references. Use parentheses and binary `+ - * << & ^ |` with Rust precedence. Each literal or name allows one unary `!` or signed `-`. A parenthesized constant expression also allows `!`. A shift count must be a single unsuffixed literal or named integer constant of any supported type, from zero to one less than the left operand’s width. Arithmetic overflow in any constant subexpression is rejected. Left shifts discard bits above the type width. All constants must resolve without cycles, even if unused. Constant names cannot collide with parameters or the Rust names of active functions.
- Define up to 16 private `const fn` helpers. Each body must be a single constant expression. Parameters and the result may use different supported integer types, with explicit `as` casts for conversions. Use each helper at least once as a complete constant initializer, for example `const OFFSET: usize = offset(3, STRIDE);`. Arguments must be integer literals or named constants of the parameter type, optionally negated for signed types. The compiler checks each call before emitting any exported functions. It rejects unused helpers, nested calls and runtime calls to these helpers.
- Start an exported function body with up to 16 immutable bindings, such as `let bits = x & MASK;` or `let step: usize = 4;`. Each must have the function's scalar type. The parser infers it from annotations, parameters, constants, literal suffixes or later uses, including the return expression. Unconstrained integers default to `i32`. Initializers can reference earlier bindings and use the same expressions as the result. Shadowing, mutation and destructuring are unsupported.
- Finish with a tail expression or `return expr;`. Operands are parameters, locals, same-type constants or in-range decimal and `0x` literals with optional underscore separators and matching type suffixes. Use binary `+ - * & ^ |`, parentheses, and a single unary `!` or signed `-` directly on an operand. Function arithmetic wraps at the scalar width. Signed values use the same register bits as unsigned values. On soft-float, `-Coverflow-checks=y` rejects binary runtime arithmetic and negation of bindings. Checked constant evaluation, bitwise operations, signed literals, forwarding and tracked formatting remain available.
- Pass custom configuration with `--cfg MODULE`, `--cfg='CONFIG_FAST="y"'` or `@file` containing one literal `--cfg=...` argument per line, as in Kbuild's generated `rustc_cfg`. Bare keys and quoted values are independent. Keys must start with an uppercase ASCII letter. Values support printable ASCII without escapes or embedded quotes. Limits are 65,536 arguments of at most 255 bytes each, excluding `--cfg=`. Built-in predicates such as `target_arch` are unsupported.
- Use function attributes such as `#[cfg(all(MODULE, CONFIG_FAST = "y"))]` and use `if cfg!(MODULE) { x + 1 } else { x }` in initializers and results. Predicates allow eight levels of `all`, `any` and `not`. The GPU validates disabled functions and both scalar arms before retaining the selected tokens. An input with no active exports fails.
- Limits are 16 KiB of ASCII source, 63 bytes per name, 64 tokens per expression or initializer and eight nested parentheses. Ordinary `//` comments, leading `//!` crate docs before `#![no_std]` and `///` docs on module items are supported. Reserved names, C lexer keywords, double-underscore function, parameter and local names, block comments, other doc comments, other attributes, general calls, generics, imports and other macros are excluded. The driver recognizes a bounded list of lint levels that leave the object unchanged. It does not run Clippy, rustdoc or Rust warning passes. Macro-only prefix remapping has no effect on this subset because it cannot generate source paths and a tracked panic receives the original caller location.
- Run `tests/aarch64/rust.sh` for CPU tests that compare device lowering with lexed C tokens and check cold placement and direct branch relocations. Set `GPUCC_TEST_RUST_ABI=1` for `aarch64-unknown-linux-gnu` or `GPUCC_TEST_RUST_SOFTFLOAT=1` for `aarch64-unknown-none-softfloat` to run QEMU checks. Both can run together. The panic tests use the production ELF layout and writer under cooperative CPU emulation and link the resulting object with a Rust caller, core and panic handler. The soft-float suite also compares complete synthetic library objects with rustc 1.100.1 and checks dependency discovery. These checks require rustc 1.100 with the selected targets, GNU AArch64 binutils and `qemu-aarch64-static`. Set `GPUCC_TEST_RUST_BUILD_ERROR` to an absolute path to Linux’s `rust/build_error.rs` to exercise the original source in the panic tests. Set `GPUCC_TEST_RUST_CFG` to a generated response file to verify each configuration entry. Pass `./build/gpucc` as its argument to also test driver rejection and the C ABI on a CUDA host with the ARM64 test toolchain.

The ARM64 driver supports the kernel options `-falign-functions=8`, `-mbranch-protection=pac-ret` and `-fpatchable-function-entry=4,2`. It emits PAC metadata, signs non-leaf return addresses and creates a linked patch table per code section. Checked addition, subtraction and multiplication support independently signed integer inputs and destinations up to 64 bits. The GNU `__builtin_add_overflow_p`, `__builtin_sub_overflow_p` and `__builtin_mul_overflow_p` forms evaluate the third expression for its side effects and use its integer type or bit-field width to test the range. These predicates support runtime expressions. Constant-expression evaluation is outside this subset. See the [object comparison guide](docs/arm64-parity.md) for testing with compiler databases.

`-fstack-protector-strong` defaults to the global runtime guard `__stack_chk_guard`. Select the per-task kernel guard with `-mstack-protector-guard=sysreg`, `-mstack-protector-guard-reg=sp_el0` and an aligned `-mstack-protector-guard-offset=N` from 0 to 32760. It conservatively guards functions with local arrays, aggregates, address-taking or dynamic stack allocation. The `no_stack_protector` attribute and `-fno-stack-protector` disable instrumentation. When `qemu-system-aarch64` is installed, the test suite exercises both normal returns and a changed guard at EL1.

ARM64 supports up to 1,536 custom sections and 1,536 custom data items per translation unit. The section tests link and execute a file with over a thousand relocated pointers. ARM64 places constant objects in read-only storage. With `-fPIC`, constants that need dynamic relocations use `.data.rel.ro`. The tests exercise mutable pointers to const data, const pointers, zero-initialized objects and over-aligned objects with and without `-fdata-sections`.

For ARM64 ELF, `-g` and `-gdwarf-4` enable experimental DWARF 4 output. Each compiled function has a name, address range, and one line record for its opening brace. This provides function-level symbolization. Statement-level stepping, types, local variables and exact locations across multiline macro expansions or precompiled headers are still missing. Use `-g0` to disable debug output. The linker driver accepts `-fuse-ld=lld` when LLD is installed. The target accepts `-fcf-protection=none` because it emits no x86 CET instructions. Run `tests/aarch64/debug.sh` for relocation, symbolization and link tests.

Integer composites up to 16 bytes can use one or two general registers. The backend also supports indirect arguments and x8 results for larger structs containing an integer, a pointer or a fixed nonempty array of either, with alignment up to eight bytes. Naturally aligned structs containing up to four contiguous floats or four contiguous doubles, including [nested structs and fixed arrays](tests/aarch64/nested-abi.sh), use SIMD registers when available. The [aggregate tests](tests/aarch64/hfa.sh) cover GCC calls in both directions and variadic register and stack arguments. General vector arithmetic and general inline assembly remain outside this subset. The emitter recognizes empty barriers, a scalar `fcvt %s0, %h1` template and selected cache maintenance operations. The Linux syscall form uses explicit register variables with `svc #0`. The integrated assembler handles selected barriers, bit reversal instructions and the Linux read and write prefetch templates. It also recognizes single-instruction Linux `ldar` and `stlr` templates with Q memory constraints, selected `mrs` register reads and the five-field Linux `mrs_s` template, including `sp_el0` and `tpidr_el0`, and the `yield`, `wfe`, `sev`, `sevl` and `nop` hints. Privileged instructions require an appropriate execution level. ARM64 `__builtin_prefetch` evaluates the address and emits PRFM for constant read/write and locality hints. `-Wa,-march=armv8.5-a` enables `sb` and `bti` templates without changing the C target. The assembler recognizes selected Linux arm64 verbose relative BUG and WARN templates, emitting a BRK instruction and a pair of PREL32 relocations for each record. File names use the ordinary read-only section. A limited three-operand assembly loop supports non-temporal pair loads and stores with q0 and q1, immediate arithmetic and a local backward branch. System header vector types are opaque declarations. The driver reports errors for detected unsupported operations and does not automatically recompile with GCC. Some unsupported C can still be accepted by the experimental frontend. Validate generated code against a reference before using it.

File-scope `__thread` and `_Thread_local` variables use TLS symbols and storage. [TLS tests](tests/aarch64/tls.sh) check static and shared library links, imported variables and isolation between two threads.

The [standalone assembler](src/gpu_a64_data_asm.cuh) handles one preprocessed `.S` input with `-c`. It accepts either read-only data directives for embedding binary resources or a [subset of AArch64 instructions](src/gpu_a64_text_asm.cuh) in `.text`. CUDA parses the source, resolves local branches and emits AArch64 ELF. The host reads requested binary files. See [supported directives and limits](docs/arm64-parity.md).

The [digit loop tests](tests/aarch64/digit-loop.sh) check unsigned
shift-and-subtract loops, including integer square root. For an eligible
64-bit loop the optimizer proves the initial bit from a static inline
leading-zero helper, checks both paths through the conditional update
and emits a frameless loop with conditional selects. The tests include
a different stride and a strict comparison that must retain its original
behavior.

The [guarded division tests](tests/aarch64/ratio.sh) exercise a compact
sequence for unsigned 64-bit division by a helper's return value followed
by multiplication. The optimizer checks the zero paths and the call
arguments in GPU IR. In optimized non-PIC kernel builds it can also inline
this operation into a wrapper that selects a nonzero fallback. This pass
requires unwind tables and DWARF to be disabled.

The [power tests](tests/aarch64/power.sh) cover binary exponentiation
with an unsigned 32-bit exponent and a 64-bit product. The optimizer
checks the zero exit, the taken and skipped multiply, and both loop
updates. It selects a register-only loop when these conditions hold.
The tests include a scaled result and a reduction over the second bit.

The [wide arithmetic tests](tests/aarch64/wide.sh) exercise local signed and unsigned 128-bit values. Addition and subtraction propagate carry and borrow, multiplication retains the cross products, and shifts and comparisons use both halves. Signed and unsigned division and remainder use a 128-step integer loop. Direct and variadic calls use even-numbered general register pairs or aligned stack slots. Floating-point conversions of 128-bit integers remain unsupported. Nonzero constant depths up to 64 for frame and return address builtins require a valid frame chain.

The [jump-label tests](tests/aarch64/jump.sh) exercise Linux arm64 static-key templates with a NOP or direct branch and a single alternate label. The ELF writer emits two PREL32 offsets and a PREL64 key with its branch bit in each `__jump_table` record. The test patches both instructions in a QEMU process and verifies both paths.

The [32-bit NEON tests](tests/aarch64/neon32.sh) cover four-lane unsigned
addition, XOR, halfword reversal, immediate shifts, shift-right insertion and
transposition. They check both halves of a vector across calls to GCC,
including unaligned byte stores. Shift counts must be constant expressions.
The header aliases its 128-bit types to a shared storage type, so it does
not check all ACLE type distinctions.

The bundled [NEON header](include/aarch64/arm_neon.h) supports 16-byte loads, 64-bit lane selection and extraction, XOR and interleaved byte loads and stores with `vld4q_u8` and `vst4q_u8`. The compiler uses AAPCS64 SIMD registers for short vectors and homogeneous structs containing a single array of up to four vectors. The interleaved operations use LD4 and ST4. Run [the GCC interoperability test](tests/aarch64/interleave.sh) to check register, stack and variadic transfers. The default ARM64 target defines `__ARM_NEON` unless `-mgeneral-regs-only` is active.

`-march=armv8-a+crypto` also enables carryless multiplication via PMULL. A later `-march=armv8-a` disables the crypto extension. General vector indexing, AES and SHA intrinsics remain unsupported. The ARM64 backend expands explicit `__builtin_memcpy` and `__builtin_memset` calls into byte loops.

The ARM64 backend implements naturally aligned 1-, 2-, 4- and 8-byte atomic operations. It handles scalar `__atomic_load_n`, `__atomic_store_n`, `__atomic_exchange_n`, `__atomic_compare_exchange_n`, byte test-and-set and clear, integer add, subtract, AND, NAND, OR and XOR with old or new results, and the corresponding legacy `__sync` arithmetic and compare-and-swap builtins. Variable memory orders use sequential consistency. Compare-and-exchange uses a strong operation even when a weak one is permitted. The backend uses exclusive load/store loops on Armv8-A.

The bundled [atomic header](include/stdatomic.h) supports AArch64 integer and pointer operations, flags and fences. Direct reads and assignments of supported `_Atomic` scalars use sequential consistency. Integer increments, decrements and compound add, subtract and bitwise updates use atomic read-modify-write operations. Aggregate atomics remain unsupported.

For atomic pointers to complete, fixed-size objects, C11 `atomic_fetch_add`, `atomic_fetch_sub`, their explicit forms and the operators `++`, `--`, `+=` and `-=` count elements. GNU `__atomic` and `__sync` pointer arithmetic counts bytes. The [ordering tests](tests/aarch64/atomic-order.sh) and [pointer tests](tests/aarch64/atomic-pointer.sh) check instruction selection and call the generated functions from GCC under QEMU.

With `-march=armv8.2-a`, those loops use Large System Extensions (LSE) instructions where available. NAND still uses an exclusive loop. The [ACLE header](include/aarch64/arm_acle.h) provides CRC32 and CRC32C intrinsics for 8-, 16-, 32- and 64-bit inputs. Use `-march=armv8.2-a+crypto` to also enable the polynomial subset. The compiler still targets Linux ELF and implements only part of this architecture. For example, it has no general QRDMX intrinsics. The `-mtune=cortex-x3` policy currently selects 32-byte function alignment in optimized builds except `-Os`. An explicit `-falign-functions=8`, `16` or `32` takes priority.

ARM64 variadic definitions support general and floating-point register saves, stack overflow arguments, integer composites, `va_copy` and passing `va_list` by value. The tests call across the GCC ABI in both directions and forward a list to libc. `-mgeneral-regs-only` omits the vector register saves. The unwind table flags emit DWARF frame information, tested with `_Unwind_Backtrace` with and without PAC.

The frontend distinguishes incomplete trailing arrays from fixed zero- and one-element arrays under `-fstrict-flex-arrays=3`. It resolves direct `counted_by` references after parsing a record, including forward references. Support for `__builtin_dynamic_object_size` and `__builtin_counted_by_ref` is limited to direct field accesses on local objects or pointers.

The C11 and C17 dialect flags set `__STDC_VERSION__`, with `__STRICT_ANSI__` in ISO mode. For ARM64 userspace C the preprocessor advertises GNU C compatibility level 4.4 so glibc can use scalar math builtins. C++ uses GNU header compatibility level 13.0 so glibc retains the distinct `_Float128` and `_Float64x` types. The C++ language subset described above still applies. ARM64 builds with `-D__KERNEL__` retain their kernel GNU C compatibility definitions. Multiline macro bodies use the closing line for that configuration, matching Clang, and the opening line in userspace, matching GCC. Arguments keep their own source lines. Active `#error` directives and unresolved includes stop ARM64 compilation. `-nostdinc` also suppresses bundled include paths. Missing forced headers or more than eight forced includes are errors.

The ARM64 driver and GPU implement a [subset of named warnings and error checks](docs/arm64-diagnostics.md). Unsupported `-Werror` and `-Werror=...` options stop compilation. The [Mesa runtime checks](docs/arm64-mesa.md) exercise selected utility and math objects from a source comparison.

For a single input, `-E -P` writes GPU-preprocessed source without line markers to stdout or a file selected by `-o`. It stops before lexing and code generation. ARM64 numbers `__COUNTER__` expansions in ordinary source text in translation-unit order, including forced headers. Counters inside conditional directives and computed include names are outside this subset.

The driver writes make dependencies for `-MD`, `-MMD` and the kernel's `-Wp,-MMD,FILE` form. It supports `-MF`, `-MT`, `-MQ`, `-MP` and `-isystem`. Included headers use normalized absolute paths. Supply a separate dependency output for each input. `-pthread` defines `_REENTRANT` and is forwarded when linking.

The [population count tests](tests/aarch64/popcount.sh) cover scalar 8-, 16-, 32- and 64-bit counts under `-mgeneral-regs-only`, including similar expressions with different masks and shifts that must retain their original behavior.

Optimized ARM64 builds recognize some 32-bit and 64-bit leading and trailing zero counts across up to two levels of static inline calls. The GPU checks the zero case separately before replacing a guarded expression with `clz` or `rbit` followed by `clz`. The pass tracks at most 64 helper summaries per translation unit and skips expressions with unrecognized operations.

The AArch64 optimization flags enable gpucc's own instruction selection. `-O2`, `-O3` and `-Os` shorten immediate loads, shifts and branches. `-O3` also lowers multiplication by a positive power of two to a shift. At `-O3`, a scalar floating-point wrapper that forwards its input and optionally one constant integer argument can use a sibling branch. Use `-fno-optimize-sibling-calls` to keep the call and return. Short integer expressions can use frameless returns, bit-field extraction and multiply-add instructions. Optimized builds can omit unreferenced file-scope read-only static objects, including pointer tables and their initializer relocations. Objects marked `used` or `volatile` are retained. These passes do not reproduce the GCC or LLVM optimizer. The driver accepts `-mcmodel=tiny` for short-range references and `-mstrict-align` for bytewise accesses to potentially unaligned scalar data. With `-fno-math-errno`, scalar square roots can use `fsqrt`. For float and double, `__builtin_signbit`, `__builtin_isfinite` and `__builtin_isnormal` inspect the sign and exponent bits. `__builtin_isinf` and `__builtin_isinf_sign` also check the fraction to distinguish infinity from NaNs. The latter returns −1 for negative infinity, 1 for positive infinity and 0 otherwise. The `__builtin_signbitl` spelling also works with float and double operands in glibc dispatch macros. AArch64 ELF supports `long double f(long double x) { return __builtin_fabsl(x); }` and exact C++ calls through a matching namespace inline overload in the same return position. The parameter and result must be spelled `long double`. The generated leaf keeps both in `q0` and clears only bit 127, preserving NaN payloads and mapping negative zero to positive zero. General binary128 expressions and calls remain unsupported. Scalar `lrint` and `lrintf` can use `frintx` followed by `fcvtzs`. The `__builtin_aarch64_get_fpcr` and `__builtin_aarch64_set_fpcr` builtins read and write the floating-point control register. The test suite checks native ARM64 execution under QEMU with an independent GCC caller.

For supported scalar floating-point operations, `-ffp-exception-behavior=maytrap`
preserves control dependencies and cancels an earlier `-fno-trapping-math`.
The [exception tests](tests/aarch64/maytrap.sh) check the hardware status
flags after both taken and skipped divisions. The driver accepts
`--no-default-config` and reads no implicit configuration files.
The Linux target rejects `-fasync-exceptions`. See [Windows ARM64 objects](#experimental-windows-arm64-objects) for the restricted COFF support.

## How It Works

```mermaid
flowchart LR
    VFS["Host VFS<br/>(1x H2D copy)"] --> PP["GPU Preprocessor<br/>+ Multi-PCH"]
    PP --> LEX["9-State DFA<br/>Monoid Lexer"]
    LEX --> IDX["Radix-Sort<br/>Brace Indexer"]
    IDX --> DECL["GPU Decl Pass<br/>+ Dead-Code BFS"]
    DECL --> CG["GPU Parse → IR<br/>→ RegAlloc → x86-64"]
    CG --> ELF["Parallel GPU<br/>ELF64 Emitter"]
```

- **9-State DFA Monoid Lexing**: C lexical states are packed into a 64-bit finite transformation monoid and resolved across raw source bytes via parallel prefix scan, followed by shared-memory coalesced tokenization.
- **Parallel Structural Indexing**: Brace nesting depth is computed via prefix sum and matched with a radix sort, giving every thread $O(1)$ `{` ↔ `}` jumps to skip function bodies during declaration analysis.
- **Automatic Multi-PCH in VRAM**: Common header closures (like Linux kernel headers) are preprocessed and declaration-parsed once and cloned across translation units on GPU.
- **Function- & Intra-Function Parallelism**: Live functions are work-stolen across SMs, and giant functions (such as SQLite's `sqlite3VdbeExec`) split `switch` arms across parallel GPU workers.

For the full pipeline breakdown and the four explored GPU architectures (`--arch=A|B|C|D`), see [docs/architecture.md](docs/architecture.md).

---

## Booting Linux 6.12.6 in QEMU

All **1,648 C files** of an expanded `x86_64` SMP Linux 6.12.6 kernel (SMP, PCI, ACPI, VirtIO, TCP/IP, ext4, overlayfs, cgroups, io_uring, 40 crypto drivers) compile on GPU and boot cleanly in QEMU (`-smp 2`):

```text
Linux (none) 6.12.6 #2 SMP x86_64 GNU/Linux
nproc: 2 | online: 0-1
PCI devices: 8 | VirtIO devices: 2
PING 127.0.0.1: 2 packets transmitted, 2 received, 0% packet loss
crypto drivers: 40
cgroups: cpu cpuacct blkio devices freezer pids
GPUCC_VM_BOOT_OK
```

Full kernel ABI details, inline-assembly handling, and object accounting are in [docs/linux-kernel.md](docs/linux-kernel.md).

---

## Current Limitations

- **Experimental research compiler**: Built to test how far full-GPU compilation can go, not a drop-in production replacement for GCC or Clang.
- **`-O0` / `-O1` codegen tier**: Optimizes for compile speed (peepholes + loop-weighted register allocation), not `-O2`/`-O3` runtime throughput. Generated code is competitive with `gcc -O0` (and up to 50% smaller on `zstd`), but trails `gcc -O2` by ~2–7× on compute-heavy loops.
- **Minimal diagnostics**: Targets valid C99 / GNU-C codebases and does not yet produce rich human-readable syntax error messages.
- **Inline assembly**: ~92% of kernel functions emit x86-64 machine code and ELF64 directly on the GPU; the ~8% with complex directive/label GNU inline `asm` are lowered to compact slices, assembled in-process on the host CPU (`host_mini_x86_asm.hpp`), and merged in memory with zero `/usr/bin/as` forks.
- **CUDA-only**: Requires an NVIDIA GPU (`sm_75`+ tested; auto-detected by `Makefile`).

---

## Roadmap

- [ ] **Full C99 compliance**. Close remaining edge cases in preprocessor, types, and ABI lowering
- [ ] **Broader C standards**. Fuller C11, C17, and C23 support
- [ ] **Optimization levels**. `-O1` / `-O2` GPU IR passes, broader inlining, and improved register allocation
- [ ] **GPU-native linking**. Move symbol resolution and ELF linking onto the GPU alongside compilation
- [ ] **Debug symbols**. DWARF (`-g`) emission for `gdb` / profiling
- [ ] **Better diagnostics**. Source-mapped error messages, warnings, and recovery
- [ ] **Wider GPU support & tuning**. Optimize across more NVIDIA architectures, and explore AMD GPU support (HIP / ROCm)
- [ ] **Expanded test suite**. Broader C conformance tests, fuzzing, and automated regression checks
- [ ] **C++ support**. Exploratory frontend/IR work for a practical C++ subset

---

## Documentation

- [docs/architecture.md](docs/architecture.md) — GPU frontend/backend pipeline, Multi-PCH, and repository layout
- [docs/benchmarks.md](docs/benchmarks.md) — Detailed compile-time, per-stage, and generated-binary benchmarks
- [docs/linux-kernel.md](docs/linux-kernel.md) — Compiling and booting Linux 6.12.6 in QEMU
- [docs/daemon.md](docs/daemon.md) — Resident GPU daemon & zero-CUDA `gpucc-client`

## License

[MIT](LICENSE)

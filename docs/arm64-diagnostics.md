# Experimental AArch64 diagnostics

Enable an individual error check with `-Werror=NAME`. The driver rejects
blanket `-Werror` and unimplemented `-Werror=NAME` options.

## Nonfatal warnings

The following options can also report warnings and continue compilation.

| Option | Check |
| --- | --- |
| `-Wframe-larger-than=N` | The fixed ARM64 stack frame exceeds N bytes after register allocation. Includes aligned locals and saved registers. Excludes dynamic stack allocations and temporary pushes. |
| `-Wmissing-declarations` | A global function definition has no prior declaration. |
| `-Wmissing-prototypes` | Uses the same prior-declaration check. Does not distinguish a prior old-style declaration. |
| `-Wimplicit-fallthrough` | A switch case has no terminating statement or explicit fallthrough attribute. |
| `-Wformat` | A direct printf-family call has a narrow string literal with mismatched sequential operands. |
| `-Wformat-security` | A direct printf-family call uses a lone identifier as the format with no values to format. |
| `-Wmissing-include-dirs` | An explicit `-I` or `-isystem` directory is unavailable. |

Use `-Wno-NAME` to disable a warning. `-Wno-error=NAME` removes promotion
without enabling a disabled warning. For example,
`-Werror=frame-larger-than=2048 -Wno-error=frame-larger-than` warns when a
frame exceeds 2,048 bytes. Each GPU check reports once per affected
function. Warning severity does not affect the emitted instructions.

## Error-only GPU checks

For these checks, both `-Wno-error=NAME` and `-Wno-NAME` disable the error.
The compiler does not emit a lower-severity warning for them.

| Name | What the check covers |
| --- | --- |
| `date-time` | Expansion of the predefined date, time or timestamp in ordinary code |
| `implicit-function-declaration` | Direct calls without an earlier declaration in the same token stream |
| `strict-prototypes` | Empty parameter lists on the first file-scope declaration |
| `implicit-int` | Missing type specifiers on simple file-scope declarations |
| `ignored-qualifiers` | Top-level const or volatile on simple function return types |
| `return-type` | Invalid returns and reachable fallthrough in non-void functions |
| `vla` | Local variable length arrays |
| `pointer-arith` | Void and function pointer arithmetic, including increments and sizeof |
| `int-conversion` | Implicit pointer and integer conversions in scalar assignments, calls and returns |
| `incompatible-pointer-types` | Selected mismatches in pointee types in those contexts |
| `sizeof-array-div` | Direct division of an array size by a different element size |
| `empty-body` | Empty conditional statements |

Coverage is partial. The compiler can miss errors or reject valid programs
involving redeclarations, unused inline bodies, global initializers,
constant expressions for null pointers, function pointer signatures,
precompiled headers and macros used in preprocessor directives. The format
checker skips positional operands, concatenated literals, va_list variants
and user-defined wrappers. The switch check does not see source comments.
For hosted C, reaching the end of main returns zero. With `-ffreestanding`,
main follows the ordinary function checks.

## Driver checks

| Name | What the check covers |
| --- | --- |
| `unknown-warning-option` | Warning names outside gpucc's supported set |
| `unused-command-line-argument` | Link-only flags and inputs in compile mode, and unused driver arguments |
| `option-ignored` | Dependency switches without dependency generation, disabled line markers outside preprocessing and unsupported diagnostic formatting |
| `ignored-optimization-argument` | Inactive CPU tuning at -O0 and unsupported optimization switches |

These checks use gpucc's own option set. For example, Clang accepts
warning groups that gpucc does not implement. In [source comparison
mode](arm64-parity.md), skipped warning flags remain visible and prevent
acceptance even when a file matches byte for byte.

Run `GPUCC=./build/gpucc tests/aarch64/diagnostics.sh` for positive and
negative checks. They require CUDA, the AArch64 GNU toolchain and
`qemu-aarch64-static`.

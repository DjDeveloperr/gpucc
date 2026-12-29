# Experimental AArch64 error checks

Enable an individual check with `-Werror=NAME`. The last setting for a name
wins. Both `-Wno-error=NAME` and `-Wno-NAME` disable that error check.
Disabling an error does not produce a lower-severity warning. The ARM64
driver rejects blanket `-Werror` and unimplemented `-Werror=NAME` options.

## GPU checks

| Name | What the check covers |
| --- | --- |
| `date-time` | Expansion of the predefined date, time or timestamp in ordinary code |
| `implicit-function-declaration` | Direct calls without an earlier declaration in the same token stream |
| `missing-prototypes` | Global function definitions without a prior declaration |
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
| `implicit-fallthrough` | Switch cases without a terminating statement or explicit fallthrough attribute |
| `format` | Direct printf-family calls with a single narrow string literal and sequential operands |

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

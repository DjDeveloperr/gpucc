# Experimental AArch64 diagnostics

Enable an individual error check with `-Werror=NAME`. The driver rejects
blanket `-Werror` and unimplemented `-Werror=NAME` options.

## Warning groups

Group coverage follows the checks implemented in gpucc. It does not cover
every warning issued by GCC or Clang.

- `-Wunused` enables unused function, variable, static constant and set-variable checks.
- `-Wall` adds misleading indentation, printf format, pointer sign,
  unknown pragmas, format truncation and overflow, nonnull comparisons
  and possibly uninitialized locals to the unused checks.
- `-Wextra` enables sign comparisons, missing field initializers, unused
  parameters, enum conversions, callback casts, switch fallthrough and
  overriding initializers, type limits and shifting negative values.

A named check takes priority over a group regardless of order. The unused
subgroup takes priority over `-Wall`. Group promotion and demotion use
`-Werror=GROUP` and `-Wno-error=GROUP`. General `-Wno-error` cancels a
preceding blanket promotion and preserves named promotions.

## Nonfatal warnings

The following options can also report warnings and continue compilation.

| Option | Check |
| --- | --- |
| `-Wenum-enum-conversion` | Binary arithmetic between distinct enumeration types. |
| `-Wenum-compare-conditional` | Conditional expressions with distinct enum alternatives. |
| `-Wframe-address` | Nonzero constant frame and return address depths. |
| `-Waddress-of-packed-member` | Address of a member with insufficient alignment. |
| `-Wdefault-const-init-unsafe` | Selected uninitialized local const declarations. |
| `-Wgnu` | GNU omitted middle operands and inferred `__auto_type` declarations. |
| `-Wformat-truncation-non-kprintf`, `-Wformat-overflow-non-kprintf` | Size checks on literal snprintf and sprintf formats containing pointer conversions. |
| `-Wmissing-format-attribute` | Simple variadic wrappers passing their format parameter to a known va_list function. |
| `-Wunused-const-variable` | Unused file-scope static constants. Level one and the group default check the primary file. Level two and the explicit unnumbered option also check included headers. |
| `-Wmicrosoft-anon-tag` | Selected anonymous members declared with a named aggregate tag. |
| `-Wunaligned-access` | Nested aggregate members with inadequate alignment. |
| `-Wtrigraphs` | Ignored trigraph sequences in a GNU source file or entered header. The raw byte scan can also warn inside comments and inactive lines. |
| `-Wpsabi` | Homogeneous floating-point struct parameters containing zero-width bit-fields. |
| `-Wtype-limits` | Integer comparisons against immediate bounds that are constant due to the left operand's type. |
| `-Wtautological-constant-out-of-range-compare` | A signed constant exceeds the left operand's range after value-preserving promotion. |
| `-Wshift-negative-value` | A known negative signed integer is shifted left. |
| `-Wunterminated-string-initialization` | A local array has room for a string literal except for its terminator. |
| `-Wformat-truncation` | Minimum bytes for a literal snprintf format exceed a positive literal bound. |
| `-Wformat-overflow` | Minimum bytes for a literal sprintf format exceed a local character array. |
| `-Wunknown-pragmas` | First active pragma with an unrecognized leading name. Known namespaces such as GCC and clang are exempt. |
| `-Winvalid-pch` | A header actually included has a readable adjacent .gch file. gpucc cannot import GCC precompiled headers. |
| `-Wnonnull-compare` | A pointer marked nonnull on its definition is negated or directly compared with literal zero. |
| `-Wmaybe-uninitialized` | A simple local scalar has a conditional assignment followed immediately by a direct return. |
| `-Wsign-compare` | Integer comparisons where promotions leave opposing signs and the common type is unsigned. |
| `-Wpointer-to-enum-cast` | Direct casts of pointers to enums. |
| `-Wmissing-field-initializers` | Positional local structure initializers omit named fields. Excludes designated and zero initializers. |
| `-Woverride-init` | Repeated direct initialization of a local array element or field among the first 64 positions. |
| `-Wc2x-extensions` | Empty braced local initializers in C11 or C17. |
| `-Wcast-function-type` | Explicit casts between function pointers with incompatible results, arities or parameters. Allows the generic void callback, equal-width integer substitutions and pointer substitutions. |
| `-Wenum-conversion` | Implicit scalar conversions between distinct enum types when both types survive expression parsing. |
| `-Wpointer-sign` | Pointers to integers of the same width with different signedness in assignments, arguments and returns. |
| `-Wstrict-prototypes` | Empty parameter lists on the first file-scope declaration |
| `-Wignored-qualifiers` | Top-level const or volatile on simple function return types |
| `-Wempty-body` | Empty conditional statements |
| `-Wvla` | Local variable length arrays |
| `-Wpointer-arith` | Void and function pointer arithmetic, including increments and sizeof |
| `-Wdeclaration-after-statement` | Declarations following a statement in a parsed block. |
| `-Winit-self` | A simple scalar declaration initializes itself directly. |
| `-Wabsolute-value` | Direct calls to abs, labs and llabs with unsigned, floating-point or over-wide inputs. Also checks selected fabs and fabsf calls with integer or over-wide arguments. |
| `-Wmicrosoft-enum-forward-reference` | Plain named enum declarations and pointer references preceding a visible definition. This token check does not distinguish scopes. |
| `-Wlogical-op` | The two operands of a logical AND or OR are identical single identifiers. |
| `-Wpacked-not-aligned` | Insufficient alignment of a nested aggregate in a packed structure. |
| `-Wshift-overflow=1`, `-Wshift-overflow=2` | Signed left shifts of positive immediate values with a constant count. Level two includes shifts into the sign bit. |
| `-Wunused-but-set-parameter` | A parameter is assigned but never read. Uses the same scope limit as the unused parameter check. |
| `-Wwrite-strings` | Direct literal initialization of a writable byte pointer in a local declaration. Full const-qualified string typing is unsupported. |
| `-Wold-style-definition` | A definition uses an empty parameter list. K&R identifier lists are outside this check. |
| `-Wmisleading-indentation` | Two simple statements at the same indentation follow an unbraced control statement. Checks preprocessed lines with eight-column tab stops. |
| `-Wunused-function` | Unused static functions, excluding inline and retained definitions. Direct calls, explicit address uses and bare callback arguments in discarded inline bodies also count. |
| `-Wunused-variable` | Unreferenced simple scalar locals on the primitive declaration path. |
| `-Wunused-but-set-variable` | The only later uses of a simple scalar local are direct assignments. |
| `-Wunused-parameter` | A named parameter of a function without attributes has no use in its body. |
| `-Wundef` | The first active `#if` or `#elif` in each translation unit that evaluates an undefined identifier as zero. |
| `-Wframe-larger-than=N` | The fixed ARM64 stack frame exceeds N bytes after register allocation. Includes aligned locals and saved registers. Excludes dynamic stack allocations and temporary pushes. |
| `-Wmissing-declarations` | A global function definition has no prior declaration. |
| `-Wmissing-prototypes` | Uses the same prior-declaration check. Does not distinguish a prior old-style declaration. |
| `-Wimplicit-fallthrough` | A switch case has no terminating statement or explicit fallthrough attribute. |
| `-Wformat` | A direct printf-family call has a narrow string literal with mismatched sequential operands. |
| `-Wformat=1`, `-Wformat=2` | Level 1 checks ordinary literal formats. Level 2 adds the nonliteral and security checks and warns about two-digit and locale-dependent years in direct strftime calls. |
| `-Wformat-nonliteral` | A direct printf-family or strftime call uses a lone identifier as its format. A specific suppression leaves the security check enabled. |
| `-Wformat-security` | A direct printf-family call uses a lone identifier as the format with no values to format. |
| `-Wmissing-include-dirs` | An explicit `-I` or `-isystem` directory is unavailable. |

Use `-Wno-NAME` to disable a warning. `-Wno-error=NAME` removes promotion
without enabling a disabled warning. For example,
`-Werror=frame-larger-than=2048 -Wno-error=frame-larger-than` warns when a
frame exceeds 2,048 bytes. Function checks report once per affected function.
The preprocessor checks active branches, including forced headers. It
can miss identifiers inside nested macros and complex expressions.
Enabling `-Wundef` bypasses header and conditional caches that omit diagnostics.
On ARM64, `#ifdef __has_attribute` and `defined(__has_attribute)` recognize
the built-in probe. Conditional directives can query selected attributes,
including `aligned`, `section`, `packed`, `fallthrough` and `weak`.
An explicit macro definition takes priority. This does not implement
general feature introspection.
Warning severity does not affect the emitted instructions.

The variable and parameter checks use a token scan through the end of
the current block, limited to 2,048 tokens per declaration. They can miss
shadowed names and compound assignments. They skip inlined bodies, and
the local variable checks skip complex declarations and static objects.

## Capability checks

`-Wthread-safety` tracks up to eight held locks in straight-line code.
It checks direct acquire, release, assert, require and exclude calls, access
to guarded objects and declared lock order. `-Wthread-safety-pointer` checks
selected escapes of addresses of guarded globals. `-Wthread-safety-beta`
selects lock-order diagnostics separately. These checks cover simple
trailing GNU attributes on file-scope declarations with a named global or
first parameter as the capability. The scan skips annotated definitions
and stops at branches and other expressions it cannot model. It does
not resolve aliases, nested lock expressions or shadowed names reliably.

`--warning-suppression-mappings=FILE` accepts sections named
`[thread-safety]`, `[thread-safety-pointer]` and `[thread-safety-beta]`.
The first section applies to all three checks. Rules match the source
path of the function's opening brace. A later matching rule overrides
an earlier one. For example, the following rules suppress header
diagnostics except for one directory.

```ini
[thread-safety]
src:*include/*
src:*include/checked/*=emit
```

Run `tests/aarch64/locks.sh` to exercise the annotations and mappings.

## Diagnostic presentation

Use `-fdiagnostics-color=always`, `never` or `auto` for severity labels on
function and include warnings, undefined preprocessor identifiers and
selected driver errors. Automatic color requires a terminal and a usable
`TERM` setting. Some earlier compiler errors still use plain text.

`-fdiagnostics-show-inlining-chain` reports the innermost function and up
to eight callers for a parser error in an inlined helper. This uses the
GPU parser's actual inlining decisions. It does not reconstruct macro
expansions or record call sites for later optimization passes.

## Error-only GPU checks

For these checks, both `-Wno-error=NAME` and `-Wno-NAME` disable the error.
The compiler does not emit a lower-severity warning for them.

| Name | What the check covers |
| --- | --- |
| `date-time` | Expansion of the predefined date, time or timestamp in ordinary code |
| `implicit-function-declaration` | Direct calls without an earlier declaration in the same token stream |
| `implicit-int` | Missing type specifiers on simple file-scope declarations |
| `return-type` | Invalid returns and reachable fallthrough in non-void functions |
| `int-conversion` | Implicit pointer and integer conversions in scalar assignments, calls and returns |
| `incompatible-pointer-types` | Selected mismatches in pointee types in those contexts |
| `sizeof-array-div` | Direct division of an array size by a different element size |

Coverage is partial. The compiler can miss errors or reject valid programs
involving redeclarations, unused inline bodies, global initializers,
constant expressions for null pointers, function pointer signatures,
precompiled headers and macros used in preprocessor directives. The format
size checks count literal bytes, constant widths, some conversion minima
and the terminating byte. They skip dynamic widths and precisions. The format
checker skips positional operands, concatenated literals, va_list variants
and user-defined wrappers. The switch check does not see source comments.
For hosted C, reaching the end of main returns zero. With `-ffreestanding`,
main follows the ordinary function checks.

Direct calls to functions declared with `_Noreturn` or GNU `noreturn`
end a path for the return check. The switch fallthrough check recognizes
standalone direct calls, traps and unreachable statements. It accounts for
`break` and `continue` paths out of a terminal `do` body. An indirect call
through a function pointer does not inherit a declaration's attribute.

## Parser limits

The ARM64 parser shares 2,048 field slots between active nested aggregate
declarations. An aggregate that exceeds the scratch space triggers an
error. The switch parser has 1,024 active case slots shared by nested
switches. A GNU case range occupies two slots regardless of its width.
The compiler checks the range using the promoted selector type.

Control flow storage allows 1,025 return patches, 1,024 break patches,
512 continue patches, 1,024 goto patches and 512 labels. Overflow of these
tables stops compilation with `control flow capacity exceeded`. Other
limits, including instruction storage, can be reached first. See
[the large switch tests](../tests/aarch64/large-switch.sh) for runtime
checks and examples of rejected functions.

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

Run `GPUCC=./build/gpucc tests/aarch64/diagnostics.sh` and
`GPUCC=./build/gpucc tests/aarch64/warning-levels.sh` for positive and
negative checks. They require CUDA, the AArch64 GNU toolchain and
`qemu-aarch64-static`.

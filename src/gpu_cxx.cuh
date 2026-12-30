#pragma once
#include "common.cuh"
#include "gpu_a64_mangle.cuh"

// A positive grammar for C wrappers and scalar C++ free functions. Run after
// lexing and before indexing so linkage braces never change function depths.
// ABI names live beyond the preprocessed bytes. Keep the original source spans
// for C++ lookup, and redirect just the resolved identifier tokens for the C
// declaration pass, call lookup, relocations and ELF writer.
// An unrecognized declaration or expression fails the entire translation unit.
namespace gpu_cxx {
using a64_mangle::Kind;
enum Role : uint8_t {
    Alias, Opaque, Record, VaList, Function, Definition, Value, ThreadValue, Callback,
    ExternalArray, ArrayAlias,
    Namespace, InlineNamespace, BlockFunction, ConstantQuery, CallbackType, FunctionImport,
    EnumDispatch,
    EnumType, UnaryOverload, PairOverload, PairImport, ScopedEnum, TypeTrait, TraitAlias,
    EnumConversion, ClassTemplate, ClassAlias,
    OffsetClass, OffsetAlias, OffsetLocal, IncompleteClass, LayoutClass, ReturnsTwice,
    InlineInteger, InlineWorker, InlineRedirect, ConstantTemplate, ConstantAlias, ConstantType
};
struct Scalar {
    Kind kind; // Invalid for a pointer.
    Kind base; // Builtin pointee type or scoped enum underlying type.
    uint8_t const_mask;
    uint8_t pointers : 4; // zero to eight levels
    bool is_const : 1;
    bool volatile_base : 1; // only scalar qualification, never a volatile pointer object
    bool restricted : 1;
    bool direct_tag : 1;
    uint16_t record : 10; // one-based symbol index of a record typedef or named enum
    uint16_t tag_index : 6; // zero-based tag for an elaborated struct/union pointer

    __device__ bool wide_integer() const { return kind == Kind::Int128 || kind == Kind::UInt128; }
    __device__ bool by_value() const { return record && !pointers && kind != Kind::Named; }
    // Extended formats are supported in layout queries and signatures,
    // never as values for the generic floating-point arithmetic path.
    __device__ bool layout_float() const {
        Kind k = pointers ? base : kind;
        return k == Kind::LongDouble || (k >= Kind::BFloat16 && k <= Kind::Float64x);
    }
    __device__ bool layout_only() const { return volatile_base || layout_float(); }
    __device__ bool bfloat() const { return kind == Kind::BFloat16 || base == Kind::BFloat16; }

    __device__ bool same_as(const Scalar& other) const {
        return record == other.record && direct_tag == other.direct_tag && tag_index == other.tag_index &&
               kind == other.kind && base == other.base &&
               is_const == other.is_const && volatile_base == other.volatile_base &&
               pointers == other.pointers && const_mask == other.const_mask && restricted == other.restricted;
    }

    // Both an explicit star and an adjusted array parameter point at
    // the complete previous type, including its top-level const.
    __device__ bool pointer_to() {
        if (pointers == 8) return false;
        if (!pointers) base = kind;
        if (is_const) const_mask |= 1u << pointers;
        ++pointers;
        kind = Kind::Invalid;
        is_const = false;
        return true;
    }

    __device__ bool signature(a64_mangle::Type& t) const {
        // Opaque tags need their fully qualified ABI names. A pointer to
        // such a tag is still legal in a C linkage declaration.
        t.kind = pointers ? base : kind;
        if (t.kind == Kind::Invalid || restricted) return false;
        unsigned depth = 0;
        for (unsigned i = 0; i < pointers; ++i) {
            bool c = const_mask & (1u << i);
            bool v = i == 0 && volatile_base;
            if (c || v) {
                if (depth == a64_mangle::MaxLayers) return false;
                using Layer = a64_mangle::Layer;
                t.layers[depth++] = v ? (c ? Layer::ConstVolatile : Layer::Volatile) : Layer::Const;
            }
            if (depth == a64_mangle::MaxLayers) return false;
            t.layers[depth++] = a64_mangle::Layer::Pointer;
        }
        return true; // function parameters discard top-level const
    }
};
struct Symbol {
    uint32_t name, start;
    uint32_t off, len; // original spelling, even after rewriting token 'name'
    // label also stores the one-based original symbol index for PairImport.
    uint32_t label, alternate; // assembler string and second overload's name token
    // C uses slot zero for a private inline definition and slot one for
    // a unary constant query, a binary equality operator, a three-argument
    // conditional body or a fourth pointer parameter's record identity. C++ uses both
    // slots for forwarding targets, indexed by pointee const. Scoped
    // enums use them for the left and right shift trait indices instead.
    // Enum dispatch stores one-based callee indices by comparison result.
    // Class templates store defaults for the second and third parameters.
    // Integer-pair records store the two field names in declaration order.
    uint32_t inline_callee[2];
    Scalar type, first, trailing[2];
    uint32_t scope_id : 10; // one-based index of the namespace, zero for global
    uint32_t nonempty : 10; // one-based index of the overload taking arguments
    uint32_t arity : 7, visibility : 2;
    uint8_t tag_id; // C functions reuse this byte for pointer contracts
    Role role;
    bool cxx : 1, nothrow : 1, internal : 1;
    bool records : 1, prototype_only : 1, variadic : 1, callback_parameter : 1;
    bool called : 1, takes_pointer : 1, requires_second : 1, array_parameter : 1;
    bool null_forwarded : 1, inner_restrict : 1, must_use : 1, no_return : 1, deprecated : 1;
};
constexpr unsigned shared_symbols = 640, max_symbols = 1000;
// Small inputs keep all records in shared memory. For larger inputs
// cache only the lookup chains there. Each entry points to the previous
// declaration in its bucket, so popping a scope also undoes shadowing.
struct SymbolIndex {
    static constexpr unsigned buckets = 1024;
    uint16_t head[buckets], previous[max_symbols], bucket[max_symbols];
};
union SymbolScratch {
    Symbol local[shared_symbols];
    SymbolIndex index;
};
constexpr unsigned max_params = a64_mangle::detail::MaxParams;
static_assert(max_symbols < 1024 && max_params < 128, "C++ symbol index or arity exceeds packed field");
static_assert(sizeof(SymbolScratch) <= 40 * 1024, "C++ symbol table exceeds shared memory budget");
// _Z[N<scope>][L] + decimal length + identifier + [E] + parameter encodings + NUL.
// A parameter has at most MaxLayers qualifiers and a builtin (up to
// u6__bf16) or an Sxx_ substitution.
// One extra slot allows checking a redeclaration even when the table is full.
constexpr unsigned scope_bytes = 5 + a64_mangle::detail::MaxId;
constexpr unsigned name_bytes = scope_bytes + 3 + 3 + a64_mangle::detail::MaxId +
                                (a64_mangle::MaxLayers + 8) * max_params + 1;
// A paired overload can also have two private inline bodies. These
// signatures are limited to three arguments each.
constexpr unsigned paired_bytes = 4 * (scope_bytes + 3 + 3 + a64_mangle::detail::MaxId +
                                       3 * (a64_mangle::MaxLayers + 8) + 1);
// Large enums need only a spelling, an owner and a checked value per
// enumerator. Store that index in the same per-unit device scratch space
// as ABI names, outside the per-thread stack and shared Symbol table.
struct Enumerator {
    uint32_t name, previous;
    uint32_t owner : 31, unsigned_value : 1;
    int32_t value;
};
constexpr unsigned enum_buckets = 512, max_enumerators = 4096;
constexpr unsigned enum_heads_bytes = enum_buckets * sizeof(uint32_t);
constexpr unsigned abs_punctuation_bytes = sizeof("<0?-:") - 1;
constexpr unsigned offset_text_bytes = sizeof("struct{}.=0") - 1;
// Message-bearing attributes are sparse. Keep them outside the shared
// symbol records and retain the original literal tokens until expansion.
struct Deprecation {
    uint32_t owner, first, previous;
};
constexpr unsigned max_deprecation_bytes = 255;
constexpr unsigned source_tail = max_symbols * sizeof(Deprecation) + offset_text_bytes + abs_punctuation_bytes +
                                 enum_heads_bytes + max_enumerators * sizeof(Enumerator) +
                                 (max_symbols + 1) * (paired_bytes > name_bytes ? paired_bytes : name_bytes) +
                                 3 * sizeof("__attribute__((visibility(\"protected\")))");

// Records grow backwards from the end of the per-unit ABI scratch.
enum class Warning : uint8_t { UnusedResult, Deprecated };
struct Diagnostic {
    uint32_t line;
    Warning warning;
    bool error, has_message;
    char name[a64_mangle::detail::MaxId + 1];
    char message[max_deprecation_bytes + 1];
};

inline bool report_diagnostics(FILE* stream, const Diagnostic* records, uint32_t count, bool color) {
    bool success = true;
    while (count) {
        const Diagnostic& r = records[--count];
        if (r.error) success = false;
        const char* level = a64_severity(r.error, color);
        const char* prefix = r.error ? "error=" : "";
        if (r.warning == Warning::Deprecated)
            fprintf(stream, "gpucc: AArch64: %s: '%s' is deprecated%s%s at preprocessed line %u "
                    "[-W%sdeprecated-declarations]\n", level, r.name, r.has_message ? ": " : "",
                    r.message, r.line, prefix);
        else
            fprintf(stream, "gpucc: AArch64: %s: ignoring return value of '%s' declared with "
                    "attribute 'nodiscard' at preprocessed line %u [-W%sunused-result]\n",
                    level, r.name, r.line, prefix);
    }
    return success;
}

struct Parser {
    TokenStreamSoA& ts;
    Symbol* symbols;
    SymbolIndex* index = nullptr;
    uint32_t symbol_limit = max_symbols;
    uint32_t pos = 0, count = 0;
    uint32_t next_name = ts.src_size;
    bool short_wchar = false, optimize = false;
    uint8_t unused_result_severity = 1, deprecated_severity = 1;
    uint32_t diagnostic_count = 0, diagnostic_offset = 0, diagnostic_line = 1, deprecations = 0;
    uint32_t wide = 0, narrow = 0;
    uint8_t visibility = 0;
    uint32_t attributes = 0, integer_abs = 0, enum_updates = 0, state_calls = 0;
    uint32_t offset_text = 0, offset_records = 0, offset_fields = 0, null_arguments = 0;
    uint32_t visibility_off[4] = {};
    // Retain explicit tag spellings for the C declaration pass. A tag may
    // appear in several forward declarations but have only one definition.
    uint32_t tag_names[64] = {};
    unsigned tag_count = 0, last_tag = 0;
    uint64_t complete_tags = 0;
    uint32_t enum_heads = 0, enum_count = 0;
    uint16_t va_list_id = 0, scope_id = 0, returns_twice = 0;

    __device__ TokKind kind() const {
        return pos < ts.total_tokens ? TokKind(ts.d_kind[pos]) : TK_EOF;
    }
    __device__ bool take(TokKind k) {
        if (kind() != k) return false;
        ++pos;
        return true;
    }
    __device__ bool spelling(const char* text) const {
        return pos < ts.total_tokens &&
               dev_streq_cstr(ts.d_src + ts.d_off[pos], ts.d_len[pos], text);
    }
    __device__ bool same(uint32_t a, uint32_t b) const {
        return ts.d_kind[a] == ts.d_kind[b] &&
               ((ts.d_kind[a] != TK_IDENT && ts.d_kind[a] != TK_FLOAT64X) ||
                dev_streq(ts.d_src + ts.d_off[a], ts.d_len[a],
                          ts.d_src + ts.d_off[b], ts.d_len[b]));
    }
    __device__ unsigned bucket(uint16_t scope) const {
        return (ts.d_val[pos] ^ (scope * 0x9e37u)) & (SymbolIndex::buckets-1);
    }

    __device__ void pop_symbols(unsigned keep) {
        if (index) {
            while (count > keep) {
                --count;
                index->head[index->bucket[count]] = index->previous[count];
            }
        } else count = keep;
    }

    __device__ Symbol* lookup_in(uint16_t scope) {
        if (kind() == TK_IDENT) {
            for (uint32_t i = index ? index->head[bucket(scope)] : count; i;
                 i = index ? index->previous[i-1] : i-1) {
                Symbol& s = symbols[i-1];
                if (s.scope_id == scope && s.len == ts.d_len[pos] &&
                    dev_streq(ts.d_src + s.off, s.len, ts.d_src + ts.d_off[pos], ts.d_len[pos]))
                    return &s;
            }
        }
        return nullptr;
    }

    // An imported function shares its original declaration, call state
    // and ABI identity. A later overload must not enter an earlier using
    // declaration's candidate set.
    __device__ Symbol* imported(Symbol* s) {
        if (!s || s->role != FunctionImport) return s;
        Symbol* source = symbols + s->start;
        return source->alternate == s->alternate ? source : nullptr;
    }

    __device__ Symbol* lookup() {
        Symbol* s = lookup_in(scope_id);
        if ((!s || s->role == BlockFunction) && scope_id) s = lookup_in(0);
        // A block-scope prototype reserves an ABI identity but introduces
        // no name visible in the enclosing namespace.
        return s && s->role != BlockFunction ? imported(s) : nullptr;
    }

    __device__ Symbol* resolve() {
        Symbol* s = lookup();
        if (!s || s->role != Namespace) return s;
        if (pos+3 >= ts.total_tokens || ts.d_kind[pos+1] != TK_COLON ||
            ts.d_kind[pos+2] != TK_COLON || ts.d_off[pos+1]+1 != ts.d_off[pos+2])
            return nullptr;
        // Qualifiers are resolved before the C indexer sees the tokens.
        for (unsigned i = 0; i < 3; ++i) ts.d_kind[pos++] = TK_EXTENSION;
        Symbol* member = imported(lookup_in(uint16_t(s - symbols + 1)));
        // Parameters and automatic locals are never namespace members.
        if (!member || (member->role != Alias && member->role != Opaque && member->role != Record &&
                        member->role != Function && member->role != Definition &&
                        member->role != UnaryOverload && member->role != PairOverload &&
                        member->role != PairImport && member->role != ConstantQuery &&
                        member->role != ScopedEnum && member->role != TraitAlias &&
                        member->role != EnumConversion && member->role != ClassAlias &&
                        member->role != OffsetAlias && member->role != IncompleteClass &&
                        member->role != ArrayAlias && !constant_role(member->role))) return nullptr;
        return member;
    }

    // C has one typedef namespace, so each scoped alias needs an
    // unambiguous private spelling even across reopened namespaces.
    __device__ bool alias_name(const Symbol& sym) {
        static_assert(max_symbols <= 1000, "alias index must fit three digits");
        if (next_name >= ts.src_cap || ts.src_cap - next_name < 9) return false;
        char* dst = ts.d_src + next_name;
        const char prefix[] = "_Z_t_";
        unsigned n = sizeof(prefix)-1;
        for (unsigned i = 0; i < n; ++i) dst[i] = prefix[i];
        uint32_t index = uint32_t(&sym - symbols);
        dst[n++] = char('0' + index / 100);
        dst[n++] = char('0' + index / 10 % 10);
        dst[n++] = char('0' + index % 10);
        dst[n] = 0;
        ts.d_off[sym.name] = next_name;
        ts.d_len[sym.name] = n;
        ts.d_val[sym.name] = fnv1a_hash(dst, n);
        next_name += n + 1;
        return true;
    }
    __device__ bool reserved() const {
        // The C lexer leaves these C++17 keywords as identifiers. Reserve
        // the ABI prefix too, so a source name can never alias a lowered one.
        const char* id = ts.d_src + ts.d_off[pos];
        if (ts.d_len[pos] >= 2 && id[0] == '_' && id[1] == 'Z') return true;
        if (spelling("__builtin_is_constant_evaluated") || spelling("__bf16") ||
            spelling("_Float128") || spelling("__decltype") || spelling("__null"))
            return true;
        const char* words =
            "alignas alignof and and_eq bitand bitor bool catch char16_t char32_t class "
            "compl constexpr const_cast decltype delete dynamic_cast explicit export false "
            "friend mutable namespace new noexcept not not_eq nullptr operator or or_eq "
            "private protected public reinterpret_cast static_assert static_cast template "
            "this thread_local throw true try typeid typename using virtual wchar_t xor xor_eq";
        while (*words) {
            const char* begin = words;
            while (*words && *words != ' ') ++words;
            if (dev_streq(id, ts.d_len[pos], begin, words - begin)) return true;
            if (*words) ++words;
        }
        return false;
    }

    __device__ uint32_t enum_bucket(uint32_t name) const {
        return enum_heads + (ts.d_val[name] & (enum_buckets - 1)) * sizeof(uint32_t);
    }

    __device__ bool enumerator(uint32_t name, Enumerator& found) const {
        if (!enum_heads || ts.d_kind[name] != TK_IDENT) return false;
        uint32_t offset;
        memcpy(&offset, ts.d_src + enum_bucket(name), sizeof(offset));
        while (offset) {
            memcpy(&found, ts.d_src + offset, sizeof(found));
            if (same(name, found.name)) return true;
            offset = found.previous;
        }
        return false;
    }

    __device__ bool add(Role role, Scalar type = {}, Symbol* overload = nullptr) {
        if (kind() != TK_IDENT || count >= symbol_limit || lookup_in(scope_id) != overload || reserved())
            return false;
        Enumerator existing;
        if (!scope_id && enumerator(pos, existing)) return false;
        Symbol& sym = symbols[count++];
        sym = {};
        sym.name = pos;
        sym.off = ts.d_off[pos];
        sym.len = ts.d_len[pos];
        sym.role = role;
        sym.scope_id = scope_id;
        if (index) {
            unsigned b = bucket(scope_id);
            index->bucket[count-1] = b;
            index->previous[count-1] = index->head[b];
            index->head[b] = count;
        }
        if (overload) {
            uint16_t previous = uint16_t(overload - symbols + 1);
            if (role == UnaryOverload || role == PairOverload || role == PairImport) sym.start = previous;
            else if (role != FunctionImport) sym.nonempty = previous;
        }
        sym.type = type;
        if (scope_id && (role == Alias || role == Opaque || role == Record) && !alias_name(sym))
            return false;
        if ((role == Record || role == Opaque) && !type.record) sym.type.record = uint16_t(count);
        ++pos;
        return true;
    }

    // Several headers can declare different names for the same builtin
    // type, or repeat a compatible declaration under another include guard.
    __device__ bool va_list_alias() {
        if (Symbol* prior = lookup()) {
            if (prior->role != VaList) return false;
            ++pos;
            return true;
        }
        if (!add(VaList)) return false;
        if (!va_list_id) va_list_id = uint16_t(count);
        symbols[count-1].type.record = va_list_id;
        return true;
    }

    __device__ bool starts_array_parameter() const {
        return kind() == TK_LBRACK ||
               (kind() == TK_IDENT && pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_LBRACK);
    }

    // Capture canonical C++ types before TypeRec collapses long/long long
    // and char/signed char/unsigned char to their machine representations.
    enum class TypeUse : uint8_t { Ordinary, Parameter, Layout, Query, TraitKey, Typedef };
    __device__ bool type(Scalar& out, bool allow_record = false, bool allow_layout_only = false,
                         Symbol** callback_alias = nullptr, TypeUse use = TypeUse::Ordinary) {
        bool prefix = take(TK_CONST);
        bool vol = take(TK_VOLATILE);
        if (vol && !prefix) prefix = take(TK_CONST);
        bool opaque = false;
        out = {};
        if (kind() == TK_IDENT && spelling("bool")) ts.d_kind[pos] = TK_BOOL;
        // The C pass only needs the two-byte size and alignment for
        // bfloat layout and opaque pointers. Retain a distinct C++ type
        // for redeclarations and mangling. Never generate a scalar
        // operation, call or load using the storage representation.
        if (kind() == TK_IDENT && spelling("__bf16")) {
            out.kind = Kind::BFloat16;
            ts.d_kind[pos++] = TK_SHORT;
        } else if (kind() == TK_IDENT && spelling("_Float128")) {
            // AArch64 _Float64x and _Float128 share binary128 layout,
            // but have distinct C++ types and encodings. Keep the original
            // span for C-linkage redeclaration checks in same().
            ts.d_kind[pos++] = TK_FLOAT64X;
            out.kind = Kind::Float128;
        } else if (kind() == TK_IDENT && (spelling("decltype") || spelling("__decltype"))) {
            uint32_t start = pos++;
            if (!take(TK_LPAREN)) return false;
            ts.d_kind[start] = ts.d_kind[start+1] = TK_EXTENSION;
            if (spelling("nullptr") && take(TK_IDENT)) {
                if (!take(TK_RPAREN)) return false;
                ts.d_kind[start+2] = TK_VOID;
                ts.d_kind[start+3] = TK_STAR;
                out.kind = Kind::NullPtr;
            } else {
                if (!floating(true) || !take(TK_RPAREN)) return false;
                ts.d_kind[start+2] = TK_EXTENSION;
                ts.d_flags[start+2] = 0;
                ts.d_kind[start+3] = TK_SHORT;
                out.kind = Kind::BFloat16;
            }
        } else if (kind() == TK_IDENT && (spelling("wchar_t") || spelling("char16_t") || spelling("char32_t"))) {
            out.kind = spelling("wchar_t") ? Kind::WChar : spelling("char16_t") ? Kind::Char16 : Kind::Char32;
            bool half = out.kind == Kind::Char16 || (out.kind == Kind::WChar && short_wchar);
            // Preserve the original spelling for C linkage redeclaration checks.
            ts.d_flags[pos++] = TF_WIDE | (half ? TF_UNSIGNED : 0);
            ++wide;
            if (half) ++narrow;
        } else if (allow_record && (take(TK_STRUCT) || take(TK_UNION))) {
            if (!tag()) return false;
            out.direct_tag = true;
            out.tag_index = last_tag-1;
            opaque = true;
        } else if (kind() == TK_IDENT) {
            Symbol* sym = resolve();
            if (sym && !prefix && !vol &&
                ((use == TypeUse::Layout && sym->role == ArrayAlias) ||
                 (use == TypeUse::Query && (sym->role == ArrayAlias || sym->role == LayoutClass)))) {
                out = sym->type;
                use_name(pos++, sym->name);
                if (use == TypeUse::Query && take(TK_STAR)) out.pointers = 1;
                return true;
            }
            if (use == TypeUse::Query && sym && sym->role == OffsetAlias && !prefix && !vol) {
                out.record = sym->label;
                use_name(pos++, sym->name);
                out.pointers = take(TK_STAR) ? 1 : 0;
                return true;
            }
            if (use == TypeUse::Query && sym && !prefix && !vol &&
                (sym->role == ClassAlias || sym->role == IncompleteClass)) {
                // Only the pointer layout is observable. Never expose the
                // representation as a field, a load or a function argument.
                ts.d_kind[pos++] = TK_VOID;
                if (!take(TK_STAR)) return false;
                out.pointers = 1;
                out.base = Kind::Void;
                return true;
            }
            if ((use == TypeUse::Layout || use == TypeUse::Query) && sym &&
                sym->role == ScopedEnum && !prefix && !vol) {
                out = sym->type;
                use_name(pos++, sym->name);
                return true;
            }
            if (sym && sym->role == CallbackType && callback_alias && !prefix && !vol) {
                *callback_alias = symbols + sym->start;
                ++pos;
                return true;
            }
            if (!sym || (sym->role != Alias && sym->role != Opaque &&
                         sym->role != Record && sym->role != VaList)) return false;
            opaque = sym->role == Opaque || ((sym->role == Record || sym->role == VaList) && !allow_record);
            out = sym->type;
            if (sym->scope_id) use_name(pos, sym->name);
            ++pos;
        } else if (take(TK_VOID)) out.kind = Kind::Void;
        else if (take(TK_BOOL)) out.kind = Kind::Bool;
        else if (take(TK_FLOAT_KW)) out.kind = Kind::Float;
        else if (take(TK_DOUBLE)) out.kind = take(TK_LONG) ? Kind::LongDouble : Kind::Double;
        else if (take(TK_FLOAT32)) out.kind = Kind::Float32;
        else if (take(TK_FLOAT64)) out.kind = Kind::Float64;
        else if (take(TK_FLOAT32X)) out.kind = Kind::Float32x;
        else if (take(TK_FLOAT64X)) out.kind = Kind::Float64x;
        else if (kind() == TK_LONG && pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_DOUBLE) {
            pos += 2;
            out.kind = Kind::LongDouble;
        } else {
            bool uns = false, sig = false, has_int = false, short_int = false, character = false;
            unsigned longs = 0;
            for (;;) {
                if (!sig && !uns && take(TK_UNSIGNED)) uns = true;
                else if (!sig && !uns && take(TK_SIGNED)) sig = true;
                else if (!character && !has_int && take(TK_INT_KW)) has_int = true;
                else if (!character && !short_int && longs < 2 && take(TK_LONG)) ++longs;
                else if (!character && !longs && !short_int && take(TK_SHORT)) short_int = true;
                else if (!character && !longs && !short_int && !has_int && take(TK_CHAR_KW)) character = true;
                else break;
            }
            // TK_INT128 also covers builtin typedef spellings. Only the
            // explicit integer specifier preserves signedness in the C pass.
            if (!character && !short_int && !has_int && !longs && spelling("__int128") && take(TK_INT128))
                out.kind = uns ? Kind::UInt128 : Kind::Int128;
            else if (character) out.kind = uns ? Kind::UChar : sig ? Kind::SChar : Kind::Char;
            else if (short_int) out.kind = uns ? Kind::UShort : Kind::Short;
            else if (longs == 2) out.kind = uns ? Kind::ULongLong : Kind::LongLong;
            else if (longs == 1) out.kind = uns ? Kind::ULong : Kind::Long;
            else if (uns || sig || has_int) out.kind = uns ? Kind::UInt : Kind::Int;
            else return false;
        }
        bool suffix = take(TK_CONST);
        if (take(TK_VOLATILE)) {
            if (vol) return false;
            vol = true;
            if (!suffix) suffix = take(TK_CONST);
        }
        if (prefix && suffix) return false;
        if (vol) {
            bool character_key = use == TypeUse::TraitKey && out.kind >= Kind::WChar && out.kind <= Kind::Char32;
            if (!character_key && (out.pointers || out.kind < Kind::Bool || out.kind > Kind::ULongLong))
                return false;
            out.volatile_base = true;
        }
        // Keep wide integers out of generic scalar expressions and ABIs,
        // including indirect use via a typedef.
        bool ordinary = use == TypeUse::Ordinary || use == TypeUse::Parameter;
        if (out.wide_integer() && (ordinary || use == TypeUse::TraitKey ||
            (use != TypeUse::Query && kind() == TK_STAR))) return false;
        if (!allow_layout_only && out.layout_only()) return false;
        if (out.kind == Kind::NullPtr && (prefix || suffix || kind() == TK_STAR)) return false;
        out.is_const = out.is_const || prefix || suffix;
        if ((opaque || (ordinary && record_alignment(out))) && kind() != TK_STAR) {
            // Only a complete tagged element can form an array. The
            // enclosing parameter parser adjusts its outer bound to a pointer.
            if (use != TypeUse::Parameter || !out.direct_tag ||
                !(complete_tags & (1ull << out.tag_index)) || !starts_array_parameter()) return false;
        }
        while (take(TK_STAR)) {
            if (!out.pointer_to()) return false;
            out.is_const = take(TK_CONST);
            if (kind() == TK_RESTRICT && !spelling("restrict")) {
                out.restricted = true;
                ++pos;
            }
        }
        return true;
    }

    // A pragma is one physical line. Never consume a declaration on that
    // line or combine two lines into one valid-looking directive.
    __device__ bool pragma_visibility(uint8_t* stack, unsigned& depth) {
        uint32_t start = pos++;
        if (!spelling("pragma") || !take(TK_IDENT) || !spelling("GCC") || !take(TK_IDENT) ||
            !spelling("visibility") || !take(TK_IDENT)) return false;
        if (spelling("push")) {
            if (depth == 32 || !take(TK_IDENT) || !take(TK_LPAREN)) return false;
            stack[depth++] = visibility;
            if (spelling("default")) visibility = 1;
            else if (spelling("hidden")) visibility = 2;
            else if (spelling("protected")) visibility = 3;
            else return false;
            ++pos;
            if (!take(TK_RPAREN)) return false;
        } else if (spelling("pop") && take(TK_IDENT) && depth) {
            visibility = stack[--depth];
        } else return false;
        uint32_t eol = ts.d_off[start];
        while (eol < ts.src_size && ts.d_src[eol] && ts.d_src[eol] != '\n') ++eol;
        if (ts.d_off[pos-1] >= eol || pos >= ts.total_tokens || ts.d_off[pos] < eol) return false;
        for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_SEMI;
        return true;
    }

    // A GNU namespace visibility attribute applies to this definition
    // only. A later reopening starts with the enclosing visibility again.
    __device__ bool namespace_visibility() {
        if (!take(TK_LPAREN) || !take(TK_LPAREN) ||
            !(spelling("__visibility__") || spelling("visibility")) ||
            !take(TK_IDENT) || !take(TK_LPAREN) || kind() != TK_STR) return false;
        if (spelling("\"default\"")) visibility = 1;
        else if (spelling("\"hidden\"")) visibility = 2;
        else if (spelling("\"protected\"")) visibility = 3;
        else return false;
        ++pos;
        return take(TK_RPAREN) && take(TK_RPAREN) && take(TK_RPAREN);
    }

    // The existing declaration pass handles GNU visibility attributes for
    // both definitions and undefined references. Mark the first type token
    // until we can insert the attribute in the same backward pass as wchar_t.
    __device__ void mark_visibility(uint32_t start, uint8_t value) {
        if (!value) return;
        ts.d_flags[start] |= uint16_t(value) << 8;
        ++attributes;
    }

    __device__ bool emit_visibility(uint32_t dst, unsigned value) {
        const char* text = value == 1 ? "__attribute__((visibility(\"default\")))" :
                           value == 2 ? "__attribute__((visibility(\"hidden\")))" :
                                        "__attribute__((visibility(\"protected\")))";
        uint32_t quoted = value == 1 ? 9 : value == 2 ? 8 : 11;
        if (!visibility_off[value]) {
            uint32_t size = 26 + quoted + 3 + 1;
            if (next_name >= ts.src_cap || ts.src_cap - next_name < size) return false;
            visibility_off[value] = next_name;
            for (uint32_t i = 0; i < size; ++i) ts.d_src[next_name++] = text[i];
        }
        const uint8_t kinds[] = { TK_ATTRIBUTE, TK_LPAREN, TK_LPAREN, TK_IDENT, TK_LPAREN,
                                  TK_STR, TK_RPAREN, TK_RPAREN, TK_RPAREN };
        uint32_t off = visibility_off[value];
        for (unsigned i = 0; i < 9; ++i) {
            uint32_t len = i == 0 ? 13 : i == 3 ? 10 : i == 5 ? quoted : 1;
            ts.d_kind[dst] = kinds[i];
            ts.d_flags[dst] = 0;
            ts.d_off[dst] = off;
            ts.d_len[dst] = len;
            ts.d_val[dst] = i == 3 ? fnv1a_hash(ts.d_src + off, len) : 0;
            off += len;
            ++dst;
        }
        return true;
    }

    // A checked signed absolute-value builtin reads only its nonvolatile
    // parameter. Lower its four tokens to x < 0 ? -x : x, retaining the
    // parameter spelling and hash even when the source overlaps the result.
    static constexpr unsigned abs_marker = 4;
    __device__ void emit_integer_abs(uint32_t dst, uint32_t arg, uint32_t punctuation) {
        const uint8_t kinds[] = { TK_IDENT, TK_LT, TK_INT, TK_QUEST, TK_MINUS, TK_IDENT, TK_COLON, TK_IDENT };
        uint32_t off = ts.d_off[arg], len = ts.d_len[arg];
        uint64_t hash = ts.d_val[arg];
        for (unsigned i = 0; i < 8; ++i, ++dst) {
            bool id = kinds[i] == TK_IDENT;
            ts.d_kind[dst] = kinds[i];
            ts.d_flags[dst] = 0;
            ts.d_off[dst] = id ? off : punctuation++;
            ts.d_len[dst] = id ? len : 1;
            ts.d_val[dst] = id ? hash : 0;
        }
    }

    // Compound shifts on a narrow C integer promote to signed int.
    // Replace the operator in v <<= n with "= (unsigned)v <<" so high
    // counts have the same defined behavior as the checked operator.
    static constexpr unsigned update_marker = 128;
    __device__ void emit_enum_update(uint32_t dst, uint32_t src) {
        uint32_t cast = uint32_t(ts.d_val[src]), op = ts.d_off[src];
        uint8_t shift = ts.d_kind[src] == TK_SHL_ASSIGN ? TK_SHL : TK_SHR;
        const uint8_t kinds[] = { TK_ASSIGN, TK_LPAREN, TK_UNSIGNED, TK_RPAREN, TK_IDENT, shift };
        for (unsigned i = 0; i < 6; ++i, ++dst) {
            ts.d_kind[dst] = kinds[i];
            ts.d_flags[dst] = 0;
            ts.d_val[dst] = 0;
            if (i == 4) use_name(dst, src-1);
            else if (i == 0 || i == 5) {
                ts.d_off[dst] = i ? op : op+2;
                ts.d_len[dst] = i ? 2 : 1;
            } else {
                ts.d_off[dst] = ts.d_off[cast+i-1];
                ts.d_len[dst] = ts.d_len[cast+i-1];
            }
        }
    }

    // Replace a direct three-argument call with its checked conditional.
    // Copy backwards: the first state read can reuse the copy at offset
    // 13 after the destination has overlapped the original arguments.
    static constexpr unsigned state_marker = 8, state_tokens = 25;
    static constexpr unsigned state_extra = state_tokens - 8;
    __device__ void emit_state_call(uint32_t dst, uint32_t src, uint32_t body) {
        for (unsigned i = state_tokens; i;) {
            --i;
            uint32_t from = body+i;
            if (i == 1) from = dst+13;
            if (i == 9 || i == 18) from = src+2;
            if (i == 11 || i == 20) from = src+4;
            if (i == 13) from = src+6;
            uint8_t k = ts.d_kind[from];
            ts.d_kind[dst+i] = k;
            ts.d_flags[dst+i] = ts.d_flags[from];
            ts.d_off[dst+i] = ts.d_off[from];
            ts.d_len[dst+i] = ts.d_len[from];
            ts.d_val[dst+i] = (k == TK_IDENT || k == TK_INT) ? ts.d_val[from] : 0;
        }
    }

    static constexpr unsigned null_argument_marker = 65;
    static constexpr unsigned offset_record_marker = 16, offset_field_marker = 32;
    __device__ bool record_text() {
        if (!offset_text) {
            if (next_name > ts.src_cap || ts.src_cap-next_name < offset_text_bytes) return false;
            offset_text = next_name;
            for (unsigned i = 0; i < offset_text_bytes; ++i) ts.d_src[next_name++] = "struct{}.=0"[i];
        }
        return true;
    }
    __device__ void offset_punctuation(uint32_t dst, TokKind k) {
        ts.d_kind[dst] = k;
        ts.d_off[dst] = offset_text + (k == TK_STRUCT ? 0 : k == TK_LBRACE ? 6 :
                                     k == TK_RBRACE ? 7 : k == TK_DOT ? 8 : 9);
        ts.d_len[dst] = k == TK_STRUCT ? 6 : 1;
        ts.d_flags[dst] = 0;
        ts.d_val[dst] = 0;
    }
    __device__ void offset_token(uint32_t dst, TokKind k, uint32_t src) {
        ts.d_kind[dst] = k;
        ts.d_off[dst] = ts.d_off[src];
        ts.d_len[dst] = ts.d_len[src];
        ts.d_flags[dst] = 0;
        ts.d_val[dst] = k == TK_IDENT ? fnv1a_hash(ts.d_src + ts.d_off[dst], ts.d_len[dst]) : 0;
    }
    __device__ void emit_offset_record(uint32_t dst, uint32_t src, const Symbol& cls) {
        // typedef Class<State> Alias; becomes a private struct typedef.
        // Emit backwards so the seven original tokens may overlap.
        offset_token(dst+11, TK_SEMI, src+6);
        offset_token(dst+10, TK_IDENT, src+5);
        offset_punctuation(dst+9, TK_RBRACE);
        offset_token(dst+8, TK_SEMI, src+6);
        offset_token(dst+7, TK_IDENT, cls.inline_callee[1]);
        offset_token(dst+6, TokKind(ts.d_kind[src+3]), src+3);
        offset_token(dst+5, TK_SEMI, dst+11);
        offset_token(dst+4, TK_IDENT, cls.inline_callee[0]);
        offset_token(dst+3, TK_IDENT, symbols[cls.trailing[0].record-1].name);
        offset_punctuation(dst+2, TK_LBRACE);
        offset_punctuation(dst+1, TK_STRUCT);
        offset_token(dst, TK_TYPEDEF, src);
    }

    // AAPCS64 wchar_t and char32_t are unsigned int. The short-wchar ABI
    // and char16_t need two C specifiers. Expand backwards before indexing
    // so the lexer spans stay valid and all token arrays move together.
    __device__ bool expand_types() {
        if (!wide && !attributes && !integer_abs && !enum_updates && !state_calls &&
            !offset_records && !offset_fields && !null_arguments) return true;
        if (ts.total_tokens > ts.cap_tokens || narrow > ts.cap_tokens - ts.total_tokens ||
            attributes > (ts.cap_tokens - ts.total_tokens - narrow) / 9) return false;
        uint32_t dst = ts.total_tokens + narrow + attributes * 9;
        if (enum_updates > (ts.cap_tokens - dst) / 5) return false;
        dst += enum_updates * 5;
        if (state_calls > (ts.cap_tokens - dst) / state_extra) return false;
        dst += state_calls * state_extra;
        if (offset_records > (ts.cap_tokens - dst) / 5) return false;
        dst += offset_records * 5;
        if (offset_fields > (ts.cap_tokens - dst) / 2) return false;
        dst += offset_fields * 2;
        if (null_arguments > (ts.cap_tokens - dst) / 2) return false;
        dst += null_arguments * 2;
        uint32_t punctuation = next_name;
        if (integer_abs) {
            if (integer_abs > (ts.cap_tokens - dst) / 4 ||
                next_name >= ts.src_cap || ts.src_cap - next_name < abs_punctuation_bytes) return false;
            dst += integer_abs * 4;
            for (unsigned i = 0; i < abs_punctuation_bytes; ++i) ts.d_src[next_name++] = "<0?-:"[i];
        }
        for (uint32_t src = ts.total_tokens; src;) {
            --src;
            unsigned vis = ts.d_flags[src] >> 8;
            if (vis == null_argument_marker) {
                TokKind separator = TokKind(ts.d_kind[src]);
                uint32_t literal = uint32_t(ts.d_val[src]);
                if (!null_arguments || dst < 3 || !literal || literal >= src ||
                    (separator != TK_COMMA && separator != TK_RPAREN)) return false;
                --null_arguments;
                dst -= 3;
                offset_token(dst+2, separator, src);
                offset_token(dst+1, TK_INT, literal);
                ts.d_flags[dst+1] = TF_LONG;
                offset_token(dst, TK_COMMA, literal-1);
                ts.total_tokens += 2;
                continue;
            }
            if (vis == offset_record_marker) {
                if (!offset_records || src < 6 || dst < 12 || ts.d_kind[src] != TK_SEMI ||
                    !ts.d_val[src] || ts.d_val[src] > count) return false;
                const Symbol& cls = symbols[ts.d_val[src]-1];
                if (cls.role != OffsetClass) return false;
                --offset_records;
                dst -= 12;
                src -= 6;
                emit_offset_record(dst, src, cls);
                ts.total_tokens += 5;
                continue;
            }
            if (vis == offset_field_marker) {
                if (!offset_fields || dst < 3 || ts.d_kind[src] != TK_IDENT || ts.d_val[src] >= src)
                    return false;
                --offset_fields;
                dst -= 3;
                offset_token(dst+2, TK_IDENT, uint32_t(ts.d_val[src]));
                offset_punctuation(dst+1, TK_DOT);
                offset_token(dst, TK_IDENT, src);
                ts.total_tokens += 2;
                continue;
            }
            if (vis == state_marker) {
                if (!state_calls || src < state_tokens+7 || dst < state_tokens ||
                    ts.d_kind[src] != TK_RPAREN || ts.d_val[src] > src-7-state_tokens) return false;
                --state_calls;
                dst -= state_tokens;
                emit_state_call(dst, src-7, uint32_t(ts.d_val[src]));
                src -= 7;
                ts.total_tokens += state_extra;
                continue;
            }
            if (vis == update_marker) {
                if (!enum_updates || src < 3 || dst < 6 || ts.d_val[src] >= src-2 ||
                    (ts.d_kind[src] != TK_SHL_ASSIGN && ts.d_kind[src] != TK_SHR_ASSIGN)) return false;
                --enum_updates;
                dst -= 6;
                emit_enum_update(dst, src);
                ts.total_tokens += 5;
                continue;
            }
            if (vis == abs_marker) {
                if (!integer_abs || src < 3 || dst < 8 || ts.d_kind[src] != TK_RPAREN) return false;
                --integer_abs;
                dst -= 8;
                emit_integer_abs(dst, src-1, punctuation);
                src -= 3;
                ts.total_tokens += 4;
                continue;
            }
            ts.d_flags[src] &= 0xff;
            bool mark = ts.d_kind[src] == TK_IDENT && (ts.d_flags[src] & TF_WIDE);
            bool half = mark && (ts.d_flags[src] & TF_UNSIGNED);
            if (mark) {
                if (!wide || (half && !narrow)) return false;
                --wide;
                ts.d_flags[src] = 0;
                ts.d_kind[src] = half ? TK_SHORT : TK_UNSIGNED;
            }
            --dst;
            if (dst != src) {
                ts.d_kind[dst] = ts.d_kind[src];
                ts.d_off[dst] = ts.d_off[src];
                ts.d_len[dst] = ts.d_len[src];
                // The lexer writes values only for names and literals.
                uint8_t k = ts.d_kind[src];
                ts.d_val[dst] = (k == TK_IDENT || k == TK_INT || k == TK_FLOAT || k == TK_CHAR)
                    ? ts.d_val[src] : 0;
                ts.d_flags[dst] = ts.d_flags[src];
            }
            if (half) {
                --narrow;
                --dst;
                ts.d_kind[dst] = TK_UNSIGNED;
                ts.d_off[dst] = ts.d_off[src];
                ts.d_len[dst] = ts.d_len[src];
                ts.d_val[dst] = 0;
                ts.d_flags[dst] = 0;
                ++ts.total_tokens;
            }
            if (vis) {
                if (vis > 3 || !attributes || dst < 9 || !emit_visibility(dst-9, vis)) return false;
                --attributes;
                dst -= 9;
                ts.total_tokens += 9;
            }
        }
        pos = ts.total_tokens - 1;
        return !dst && !wide && !narrow && !attributes && !integer_abs && !enum_updates &&
               !state_calls && !offset_records && !offset_fields && !null_arguments;
    }

    __device__ void use_name(uint32_t token, uint32_t canonical) {
        ts.d_off[token] = ts.d_off[canonical];
        ts.d_len[token] = ts.d_len[canonical];
        ts.d_val[token] = ts.d_val[canonical];
    }

    __device__ bool mangle(const Symbol& fn, uint32_t token, uint32_t canonical,
                           const a64_mangle::Type* params) {
        a64_mangle::Function signature{};
        signature.name.id = {ts.d_src + fn.off, fn.len};
        if (fn.scope_id) {
            const Symbol& space = symbols[fn.scope_id-1];
            signature.name.scope = {ts.d_src + space.off, space.len};
        }
        if (fn.internal) signature.linkage = a64_mangle::Linkage::Internal;
        signature.params = params;
        signature.count = fn.arity;
        if (next_name >= ts.src_cap) return false;
        char* dst = ts.d_src + next_name;
        unsigned len = 0;
        if (a64_mangle::mangle(signature, dst, ts.src_cap - next_name, len) !=
            a64_mangle::Status::Ok) return false;
        if (token != canonical) {
            if (!dev_streq(dst, len, ts.d_src + ts.d_off[canonical], ts.d_len[canonical])) return false;
            use_name(token, canonical);
        } else {
            ts.d_off[token] = next_name;
            ts.d_len[token] = len;
            ts.d_val[token] = fnv1a_hash(dst, len);
            next_name += len + 1;
        }
        return true;
    }

    // Two C++ prototypes may share a libc entry point when adding const
    // to both the first pointer's pointee and the result. Check the entire
    // signature after undoing just that qualification change. Keep both
    // source-level identities for overload resolution and both asm labels.
    __device__ bool qualify_overload(Symbol& fn, uint32_t name, Scalar result,
                                     Scalar first, a64_mangle::Type* params) {
        if (result.same_as(fn.type)) return mangle(fn, name, fn.name, params);
        if (!fn.label || !fn.arity || fn.arity > 3 || fn.internal || result.pointers != 1 ||
            result.is_const || !first.same_as(result)) return false;
        result.const_mask ^= 1;
        if (!result.same_as(fn.type)) return false;
        if (!fn.alternate) {
            if (kind() != TK_SEMI) return false;
            params[0] = {};
            if (!result.signature(params[0]) || !mangle(fn, name, fn.name, params)) return false;
            params[0] = {};
            if (!first.signature(params[0])) return false;
            fn.alternate = name;
        }
        return mangle(fn, name, fn.alternate, params);
    }

    // The C lexer consumes identifier characters as part of a pp-number.
    // In particular a C++ user-defined literal must never become a plain int.
    __device__ bool integer() {
        if (kind() != TK_INT) return false;
        const char* text = ts.d_src + ts.d_off[pos];
        uint32_t len = ts.d_len[pos], i = 0;
        if (len > 2 && text[0] == '0' && (text[1] == 'x' || text[1] == 'X')) {
            i = 2;
            while (i < len && is_xdigit_ch(text[i])) ++i;
            if (i == 2) return false;
        } else {
            while (i < len && is_digit_ch(text[i])) {
                if (text[0] == '0' && text[i] > '7') return false;
                ++i;
            }
        }
        bool uns = i < len && (text[i] == 'u' || text[i] == 'U');
        if (uns) ++i;
        if (i < len && (text[i] == 'l' || text[i] == 'L')) {
            ++i;
            if (i < len && text[i] == text[i-1]) ++i;
        }
        if (!uns && i < len && (text[i] == 'u' || text[i] == 'U')) ++i;
        if (i != len) return false;
        ++pos;
        return true;
    }

    // A pp-number containing 'e' can also be a user-defined literal. Validate
    // the entire decimal float spelling before accepting the lexer's value.
    __device__ bool floating(bool bfloat = false) {
        if (kind() != TK_FLOAT) return false;
        const char* text = ts.d_src + ts.d_off[pos];
        uint32_t len = ts.d_len[pos], i = 0;
        while (i < len && is_digit_ch(text[i])) ++i;
        bool point = i < len && text[i] == '.';
        if (point) {
            ++i;
            while (i < len && is_digit_ch(text[i])) ++i;
        }
        if (!i || (point && i == 1)) return false;
        if (i < len && (text[i] == 'e' || text[i] == 'E')) {
            ++i;
            if (i < len && (text[i] == '+' || text[i] == '-')) ++i;
            if (i == len || !is_digit_ch(text[i])) return false;
            while (i < len && is_digit_ch(text[i])) ++i;
        } else if (!point) return false;
        if (bfloat) {
            if (!dev_streq_cstr(text+i, len-i, "bf16") && !dev_streq_cstr(text+i, len-i, "BF16"))
                return false;
            i += 4;
        } else if (i < len && (text[i] == 'f' || text[i] == 'F')) ++i;
        if (i != len) return false;
        ++pos;
        return true;
    }

    __device__ uint32_t overload_target(const Symbol& fn, bool constant) const {
        if (fn.inline_callee[constant]) return fn.inline_callee[constant];
        return constant == bool(fn.type.const_mask) ? fn.name : fn.alternate;
    }

    // Parentheses and calls are bounded independently of the GPU call stack.
    // Only declared functions may be called. No implicit C declarations.
    enum Use { NeedValue, Discard, ReturnVoid };
    // Overload resolution is bounded to a direct call with known scalar
    // arguments. Do not guess the cv-qualification of a compound expression.
    __device__ bool overload_call(const Symbol& fn, uint32_t callee, Use use, Scalar target) {
        if (use == ReturnVoid) return false;
        bool constant = false;
        for (unsigned i = 0; i < fn.arity; ++i) {
            if (i && !take(TK_COMMA)) return false;
            if (i && kind() == TK_INT && fn.trailing[i-1].kind == Kind::Int) {
                if (!integer() || ts.d_val[pos-1] > 0x7fffffff) return false;
                continue;
            }
            Symbol* arg = lookup();
            if (!arg || (arg->role != Value && arg->role != ThreadValue) ||
                ts.d_kind[arg->name+1] == TK_LBRACK) return false;
            Scalar t = arg->type;
            if (i == 0) {
                if (t.pointers != 1 || (t.base != fn.type.base && fn.type.base != Kind::Void))
                    return false;
                constant = t.const_mask != 0;
            } else {
                Scalar expected = fn.trailing[i-1];
                t.is_const = expected.is_const; // top-level const is dropped
                if (t.pointers == 1 && expected.const_mask) t.const_mask |= 1;
                if (!t.same_as(expected)) return false;
            }
            ++pos;
        }
        if (use == NeedValue && (target.pointers != 1 ||
            (target.base != fn.type.base && target.base != Kind::Void) ||
            (constant && !target.const_mask))) return false;
        use_name(callee, overload_target(fn, constant));
        return take(TK_RPAREN) && take(TK_SEMI);
    }

    // C function tag_id reserves bits 0,2 for pointer requirements
    // and 4,6 for null forwarding. Keep access modes across declarations.
    static constexpr unsigned tagged_contract = 8, memory_access = 32, no_access = 128;

    // Keep complete trivial records as aggregates for the C ABI pass. A
    // direct call must pass an actual object of the same record type at
    // each by-value position. A pointer or a same-sized record is not enough.
    __device__ bool record_call(const Symbol& fn, Use use, Scalar target) {
        if (fn.arity > 3 || fn.variadic || fn.array_parameter) return false;
        bool tagged = !fn.cxx && (fn.tag_id & tagged_contract);
        if (use == NeedValue) {
            target.is_const = fn.type.is_const;
            if (!record_match(target, fn.type, tagged)) return false;
        } else if (use == ReturnVoid && fn.type.kind != Kind::Void) return false;
        for (unsigned i = 0; i < fn.arity; ++i) {
            if (i && !take(TK_COMMA)) return false;
            Symbol* arg = lookup();
            if (!arg || arg->role != Value || ts.d_kind[arg->name+1] == TK_LBRACK) return false;
            Scalar expected = i ? fn.trailing[i-1] : fn.first;
            Scalar t = arg->type;
            t.is_const = expected.is_const;
            t.restricted = expected.restricted;
            if (!record_match(t, expected, tagged)) return false;
            ++pos;
        }
        return take(TK_RPAREN) && take(TK_SEMI);
    }

    // Resolve a simple tagged record member from its checked declaration.
    // Only direct int and char-pointer fields are admitted. Nested records,
    // arrays and bit-fields cannot masquerade as an outer field.
    __device__ bool member(bool parens, bool& writable) {
        if (parens) ++pos;
        Symbol* obj = lookup();
        if (!obj || (obj->role != Value && obj->role != ThreadValue) ||
            obj->type.pointers != 1 || !obj->type.record || ts.d_kind[obj->name+1] == TK_LBRACK)
            return false;
        unsigned owner = symbols[obj->type.record-1].tag_id;
        if (!owner) return false;
        ++pos;
        if ((parens && !take(TK_RPAREN)) || !take(TK_ARROW) || kind() != TK_IDENT) return false;
        uint32_t begin = tag_names[owner-1] + 1;
        if (ts.d_kind[begin] != TK_LBRACE) return false;
        unsigned braces = 1;
        for (uint32_t i = ++begin; i < pos; ++i) {
            TokKind k = TokKind(ts.d_kind[i]);
            if (k == TK_LBRACE) ++braces;
            else if (k == TK_RBRACE && !--braces) break;
            else if (braces == 1 && k == TK_SEMI) {
                if (i > begin && same(i-1, pos)) {
                    bool pointer = i == begin+3 && ts.d_kind[begin] == TK_CHAR_KW &&
                                   ts.d_kind[begin+1] == TK_STAR;
                    if (!pointer && !(i == begin+2 && ts.d_kind[begin] == TK_INT_KW)) return false;
                    ++pos;
                    writable = pointer && !obj->type.const_mask;
                    return !take(TK_INC) || writable;
                }
                begin = i + 1;
            }
        }
        return false;
    }

    __device__ bool null_literal() {
        if (kind() != TK_IDENT || !spelling("nullptr")) return false;
        ts.d_val[pos] = 0;
        ts.d_flags[pos] = 0;
        ts.d_kind[pos++] = TK_INT;
        return true;
    }

    // Materialize the query result in parentheses to preserve precedence.
    // A const initializer may receive trial constant evaluation, so reject
    // it unless the context is known to require a constant expression.
    __device__ bool evaluate_query(bool constant, const Symbol* helper = nullptr) {
        uint32_t name = pos - 1;
        if (!take(TK_LPAREN) || !take(TK_RPAREN)) return false;
        ts.d_kind[name] = TK_LPAREN;
        ts.d_kind[name+1] = TK_INT;
        ts.d_val[name+1] = helper && helper->start ? ts.d_val[helper->start] : constant;
        return true;
    }

    // The chain consists of namespace definitions and an optional
    // imported unary function. Only identity and promotion ranks are
    // accepted. In particular the result type cannot break a tie.
    __device__ bool unary_call(Symbol* fn, uint32_t callee, Scalar target) {
        Symbol* arg = lookup();
        if (!arg || arg->role != Value || ts.d_kind[arg->name+1] == TK_LBRACK ||
            !take(TK_IDENT) || !take(TK_RPAREN) || !take(TK_SEMI)) return false;
        Kind actual = arg->type.kind;
        Kind promoted = actual >= Kind::Bool && actual <= Kind::UShort ? Kind::Int :
                        actual == Kind::Float ? Kind::Double : Kind::Invalid;
        Symbol* best = nullptr;
        for (;;) {
            fn = imported(fn);
            if (!fn) return false;
            if (fn->first.kind == actual) { best = fn; break; }
            if (fn->first.kind == promoted) best = fn;
            if (fn->role != UnaryOverload || !fn->start) break;
            fn = &symbols[fn->start-1];
        }
        if (!best || best->type.kind != target.kind) return false;
        if (!mark_called(*best, callee)) return false;
        if (best->inline_callee[0]) use_name(callee, best->inline_callee[0]);
        else if (best->cxx) use_name(callee, best->name);
        return true;
    }

    __device__ bool shift_literal(uint32_t& value) {
        if (!integer() || ts.d_len[pos-1] > 10 || ts.d_val[pos-1] > 0x7fffffffu ||
            (ts.d_flags[pos-1] & (TF_UNSIGNED | TF_LONG | TF_LLONG))) return false;
        value = uint32_t(ts.d_val[pos-1]);
        return true;
    }

    // Scoped enums use alternate as a set of registered value operators.
    // The corresponding bits eight positions higher mark reference updates.
    __device__ unsigned enum_operator_bit(TokKind op) const {
        return op == TK_PIPE ? 1 : op == TK_AMP ? 2 : op == TK_CARET ? 4 :
               op == TK_TILDE ? 8 : op == TK_SHL ? 16 : op == TK_SHR ? 32 : 0;
    }

    __device__ TokKind updated_operator(TokKind op) const {
        return op == TK_OR_ASSIGN ? TK_PIPE : op == TK_AND_ASSIGN ? TK_AMP :
               op == TK_XOR_ASSIGN ? TK_CARET : op == TK_SHL_ASSIGN ? TK_SHL :
               op == TK_SHR_ASSIGN ? TK_SHR : TK_EOF;
    }

    // The by-value count loses top-level cv before trait selection.
    __device__ bool enum_shift_count(const Symbol& owner, TokKind op, uint32_t* constant) {
        uint32_t id = owner.inline_callee[op == TK_SHR];
        if (!id) return false;
        Symbol& trait = symbols[id-1];
        Scalar arg{};
        if (constant || kind() == TK_INT) {
            uint32_t n;
            if (!shift_literal(n) || n >= 32) return false;
            if (constant) *constant = n;
            arg.kind = Kind::Int;
        } else {
            Symbol* rhs = lookup();
            if (!rhs || rhs->role != Value || ts.d_kind[rhs->name+1] == TK_LBRACK ||
                !take(TK_IDENT)) return false;
            arg = rhs->type;
        }
        if (!(trait.start & trait_argument(arg))) return false;
        trait.called = true;
        return true;
    }

    // Only explicit casts of the exact storage type are admitted at
    // runtime. Constant evaluation performs the narrowing on literals.
    __device__ bool enum_operand(Symbol*& owner, uint32_t* constant, uint32_t promote) {
        if (!take(TK_LPAREN)) return false;
        Symbol* selected = resolve();
        if (!selected || selected->role != ScopedEnum || (owner && selected != owner) ||
            (selected->type.base != Kind::UChar && selected->type.base != Kind::UShort) ||
            !take(TK_IDENT) || !take(TK_RPAREN)) return false;
        owner = selected;
        if (constant) {
            if (!shift_literal(*constant)) return false;
            *constant &= owner->type.base == Kind::UChar ? 255u : 65535u;
            return true;
        }
        uint32_t inner = pos-2;
        Symbol* arg = lookup();
        if (!arg || arg->role != Value || arg->type.kind != owner->type.base ||
            ts.d_kind[arg->name+1] == TK_LBRACK || !take(TK_IDENT)) return false;
        if (promote) {
            ts.d_kind[inner] = TK_UNSIGNED;
            ts.d_off[inner] = ts.d_off[promote];
            ts.d_len[inner] = ts.d_len[promote];
            ts.d_val[inner] = 0;
        } else use_name(inner, owner->name);
        return true;
    }

    // Resolve the operation in the enum's associated namespace. Inline
    // the checked unsigned promotions, then narrow to the enum storage
    // type before the enclosing unsigned return conversion.
    __device__ bool enum_expression(uint32_t* constant) {
        uint32_t promote = pos+1;
        if (!take(TK_LPAREN) || !take(TK_UNSIGNED) || !take(TK_RPAREN) || !take(TK_LPAREN)) return false;
        bool unary = take(TK_TILDE);
        Symbol* owner = nullptr;
        uint32_t x = 0, y = 0;
        if (!enum_operand(owner, constant ? &x : nullptr, promote)) return false;
        TokKind op = unary ? TK_TILDE : kind();
        if ((!unary && op == TK_TILDE) || !(owner->alternate & enum_operator_bit(op))) return false;
        if (!unary) {
            ++pos;
            if (op == TK_SHL || op == TK_SHR) {
                if (!enum_shift_count(*owner, op, constant ? &y : nullptr)) return false;
            } else if (!enum_operand(owner, constant ? &y : nullptr, promote)) return false;
        }
        if (!take(TK_RPAREN)) return false;
        if (constant) {
            uint32_t value = op == TK_SHL ? x << y : op == TK_SHR ? x >> y : op == TK_TILDE ? ~x :
                             op == TK_PIPE ? x | y : op == TK_CARET ? x ^ y : x & y;
            *constant = value & (owner->type.base == Kind::UChar ? 255u : 65535u);
        } else {
            ts.d_kind[promote] = TK_IDENT;
            use_name(promote, owner->name);
        }
        return true;
    }

    // A single initialized local supports nonescaping reference updates.
    // A returned reference can only be read immediately as unsigned.
    __device__ bool enum_local() {
        Symbol* owner = resolve();
        if (!owner || owner->role != ScopedEnum || !owner->alternate || !take(TK_IDENT)) return false;
        use_name(pos-1, owner->name);
        if (!add(Value, owner->type) || !take(TK_ASSIGN) ||
            !enum_operand(owner, nullptr, 0) || !take(TK_SEMI)) return false;
        Symbol* local = &symbols[count-1];
        for (;;) {
            bool result = take(TK_RETURN);
            if (result && (!take(TK_LPAREN) || !take(TK_UNSIGNED) || !take(TK_RPAREN))) return false;
            bool update = !result || take(TK_LPAREN);
            if (lookup() != local || !take(TK_IDENT)) return false;
            if (update) {
                TokKind op = updated_operator(kind());
                if (!(owner->alternate & (enum_operator_bit(op) << 8))) return false;
                uint32_t token = pos++;
                if (op == TK_SHL || op == TK_SHR) {
                    if (!enum_shift_count(*owner, op, nullptr)) return false;
                    ts.d_flags[token] = update_marker << 8;
                    ts.d_val[token] = owner->label;
                    ++enum_updates;
                } else if (!enum_operand(owner, nullptr, 0)) return false;
                if (result && !take(TK_RPAREN)) return false;
            }
            if (!take(TK_SEMI)) return false;
            if (result) return true;
        }
    }

    // Read the same literal sequence at declaration and diagnostic time.
    // Reject unsupported escapes and nonprinting characters before storing
    // any reference, even if the caller disabled deprecation warnings.
    __device__ bool deprecation_text(uint32_t& token, char* output = nullptr) const {
        if (token >= ts.total_tokens || ts.d_kind[token] != TK_STR) return false;
        unsigned used = 0;
        do {
            uint32_t off = ts.d_off[token], len = ts.d_len[token];
            if (off >= ts.src_size || len > ts.src_size-off || len < 2) return false;
            const char* text = ts.d_src + off;
            if (text[0] != '"' || text[len-1] != '"') return false;
            for (uint32_t i = 1; i < len-1; ++i) {
                char c = text[i];
                if (c == '\\') {
                    if (++i == len-1) return false;
                    c = text[i];
                    if (c != '\\' && c != '"' && c != '\'' && c != '?') return false;
                } else if (c == '"' || c < 32 || c > 126) return false;
                if (used == max_deprecation_bytes) return false;
                if (output) output[used] = c;
                ++used;
            }
        } while (++token < ts.total_tokens && ts.d_kind[token] == TK_STR);
        if (output) output[used] = 0;
        return true;
    }

    __device__ bool deprecation_attribute(Symbol& fn) {
        fn.deprecated = true;
        ++pos;
        if (!take(TK_LPAREN)) return true;
        uint32_t first = pos;
        if (!deprecation_text(pos) || !take(TK_RPAREN)) return false;
        if (!deprecated_severity) return true;
        // The newest explicit message wins. A plain redeclaration retains
        // the last message. The canonical name token survives imports.
        Deprecation note{fn.name, first, deprecations};
        if (next_name > ts.src_cap || ts.src_cap-next_name < sizeof(note)) return false;
        memcpy(ts.d_src+next_name, &note, sizeof(note));
        deprecations = next_name;
        next_name += sizeof(note);
        return true;
    }

    // Keep the location and spelling before the call is rewritten. Scan
    // each prefix just once across both kinds of diagnostic.
    __device__ bool diagnose(uint32_t name, Warning warning, uint32_t owner = 0) {
        uint8_t severity = warning == Warning::Deprecated ? deprecated_severity : unused_result_severity;
        if (!severity) return true;
        Diagnostic record{};
        if (next_name > ts.src_cap || ts.src_cap - next_name < sizeof(record)) return false;
        uint32_t off = ts.d_off[name];
        if (off < diagnostic_offset || off >= ts.src_size) return false;
        while (diagnostic_offset < off) if (ts.d_src[diagnostic_offset++] == '\n') ++diagnostic_line;
        record.line = diagnostic_line;
        record.warning = warning;
        record.error = severity == 2;
        if (warning == Warning::Deprecated) {
            for (uint32_t at = deprecations; at;) {
                Deprecation note;
                memcpy(&note, ts.d_src+at, sizeof(note));
                if (note.owner == owner) {
                    if (!deprecation_text(note.first, record.message)) return false;
                    record.has_message = true;
                    break;
                }
                at = note.previous;
            }
        }
        uint32_t n = ts.d_len[name];
        if (n > ts.src_size - off) return false;
        if (n >= sizeof(record.name)) n = sizeof(record.name)-1;
        memcpy(record.name, ts.d_src+off, n);
        record.name[n] = 0;
        ts.src_cap -= sizeof(record);
        memcpy(ts.d_src + ts.src_cap, &record, sizeof(record));
        ++diagnostic_count;
        return true;
    }

    // Only the resolved function matters. Imports share its attributes,
    // and an overload with the same spelling may still be current.
    __device__ bool mark_called(Symbol& fn, uint32_t name) {
        fn.called = true;
        return !fn.deprecated || diagnose(name, Warning::Deprecated, fn.name);
    }

    // Instantiate a checked T(Enum) conversion. Keep the template argument
    // as the actual cast type, including aliases and wide character types.
    __device__ bool enum_conversion(const Symbol& fn, uint32_t callee, Kind target, bool discard,
                                    uint32_t* constant = nullptr) {
        Symbol& trait = symbols[fn.start];
        uint32_t open = pos;
        Scalar arg;
        if (!take(TK_LT) || !type(arg, false, true, nullptr, TypeUse::TraitKey) ||
            !take(TK_GT) || !select_trait(trait, arg) ||
            (target != Kind::Void && arg.kind != target)) return false;
        uint32_t close = pos-1;
        Symbol* owner = &symbols[trait.type.record-1];
        if (!take(TK_LPAREN) || !enum_operand(owner, constant, 0) || !take(TK_RPAREN)) return false;
        if (constant) {
            // The operand is at most 16 bits. Reject signed overflow and
            // plain char values that depend on the signedness option.
            if (arg.kind == Kind::Bool) *constant = *constant != 0;
            if (arg.kind == Kind::UChar) *constant &= 255u;
            if ((arg.kind == Kind::Char || arg.kind == Kind::SChar) && *constant > 127) return false;
            return arg.kind != Kind::Short || *constant <= 32767;
        }
        if (discard && fn.must_use && !diagnose(callee, Warning::UnusedResult)) return false;
        ts.d_kind[callee] = TK_EXTENSION;
        ts.d_kind[open] = TK_LPAREN;
        ts.d_kind[close] = TK_RPAREN;
        // Qualifiers participate in alias selection, then disappear
        // from the integral prvalue in the call expression.
        for (uint32_t i = open+1; i < close; ++i)
            if (ts.d_kind[i] == TK_CONST || ts.d_kind[i] == TK_VOLATILE) ts.d_kind[i] = TK_EXTENSION;
        return true;
    }

    __device__ bool explicit_conversion_discard(bool named) {
        uint32_t cast = pos++;
        if (named) {
            if (!take(TK_LT) || !take(TK_VOID) || !take(TK_GT) || !take(TK_LPAREN)) return false;
            ts.d_kind[cast] = TK_EXTENSION;
            ts.d_kind[cast+1] = TK_LPAREN;
            ts.d_kind[cast+3] = TK_RPAREN;
        } else if (!take(TK_VOID) || !take(TK_RPAREN)) return false;
        Symbol* fn = resolve();
        if (!fn || fn->role != EnumConversion || !take(TK_IDENT) ||
            !enum_conversion(*fn, pos-1, Kind::Void, false)) return false;
        return (!named || take(TK_RPAREN)) && take(TK_SEMI);
    }

    // GNU extern inline wrappers can select a cast for known input
    // characters and call the external symbol otherwise. Validate the
    // literal spelling in addition to the lexer's decoded value.
    __device__ bool ascii_character() {
        if (kind() != TK_CHAR || ts.d_val[pos] > 127) return false;
        const char* text = ts.d_src + ts.d_off[pos];
        uint32_t n = ts.d_len[pos];
        if (ts.d_flags[pos] & TF_WIDE) {
            if (!n || *text++ != 'L') return false;
            --n;
        }
        if (n < 3 || text[0] != '\'' || text[n-1] != '\'') return false;
        if (n == 3) {
            if (text[1] == '\\' || text[1] < 32 || text[1] > 126) return false;
        } else if (text[1] != '\\') return false;
        else if (n == 4) {
            if (text[2] != '0') return false;
        } else if (n > 6 || text[2] != 'x' || !is_xdigit_ch(text[3]) ||
                   (n == 6 && !is_xdigit_ch(text[4]))) return false;
        ++pos;
        return true;
    }

    static constexpr uint32_t guard_may_throw = 1u << 16;

    // The caller has consumed the opening parenthesis. Only direct
    // nonnegative literals and unmodified input parameters are supported.
    // GCC leaves even literal arguments external without optimization.
    __device__ bool guarded_call(const Symbol& fn, uint32_t callee, Scalar target, Use use) {
        if (use == ReturnVoid || (use == NeedValue && !target.same_as(fn.type))) return false;
        uint32_t at = pos, bounds = fn.inline_callee[1]-1;
        bool folded = false;
        if (kind() == TK_IDENT) {
            Symbol* arg = lookup();
            if (!arg || arg->role != Value || !arg->type.same_as(fn.first) ||
                (ts.d_kind[arg->name+1] != TK_COMMA && ts.d_kind[arg->name+1] != TK_RPAREN))
                return false;
            ++pos;
        } else {
            uint32_t value;
            if (kind() == TK_CHAR) {
                if (!ascii_character()) return false;
                value = uint32_t(ts.d_val[at]);
            } else if (!shift_literal(value)) return false;
            if (optimize && value >= ((bounds >> 8) & 255u) && value <= (bounds & 255u)) {
                folded = true;
                // Both result types represent the entire checked range.
                // Keep the parentheses and the exact result signedness.
                ts.d_kind[callee] = TK_EXTENSION;
                ts.d_kind[at] = TK_INT;
                ts.d_flags[at] = fn.type.kind == Kind::UInt ? TF_UNSIGNED : 0;
            }
        }
        // An optimized call through a potentially throwing redirect
        // inside noexcept needs a terminate landing pad. Never replace
        // it with an ordinary call. At -O0 the outer prototype is called.
        if (optimize && !folded && (bounds & guard_may_throw)) return false;
        return take(TK_RPAREN) && take(TK_SEMI);
    }

    // The AArch64 backend already emits these integer operations. Match
    // the operand width here, including LP64 long and long long aliases,
    // before leaving the operation and any pointer load in the stream.
    __device__ static unsigned word_bits(Kind k) {
        if (k == Kind::Int || k == Kind::UInt) return 32;
        if (k == Kind::Long || k == Kind::ULong || k == Kind::LongLong || k == Kind::ULongLong)
            return 64;
        return 0;
    }

    __device__ Kind word_operand(bool store = false) {
        bool indirect = take(TK_STAR);
        Symbol* arg = lookup();
        if (!arg || arg->role != Value || ts.d_kind[arg->name+1] == TK_LBRACK ||
            arg->type.pointers != unsigned(indirect) || arg->type.volatile_base ||
            (store && (!indirect || arg->type.const_mask))) return Kind::Invalid;
        Kind k = indirect ? arg->type.base : arg->type.kind;
        if (!word_bits(k)) return Kind::Invalid;
        ++pos;
        return k;
    }

    __device__ static unsigned bit_builtin(TokKind k) {
        if (k == TK_BUILTIN_FFS || k == TK_BUILTIN_CLZ || k == TK_BUILTIN_CTZ ||
            k == TK_BUILTIN_POPCOUNT) return 32;
        if (k == TK_BUILTIN_FFSLL || k == TK_BUILTIN_CLZLL || k == TK_BUILTIN_CTZLL ||
            k == TK_BUILTIN_POPCOUNTLL) return 64;
        return 0;
    }

    __device__ static bool unsigned_word(Kind t) {
        return t == Kind::UInt || t == Kind::ULong || t == Kind::ULongLong;
    }

    // The lexer stores integers modulo 2^64. Bound the spelling before
    // relying on the value, including full-width unsigned decimal masks.
    __device__ bool word_literal(unsigned bits) {
        if (!integer()) return false;
        uint32_t i = pos-1;
        const char* text = ts.d_src + ts.d_off[i];
        unsigned n = ts.d_len[i];
        if (n > 16) {
            if (text[0] == '0') {
                bool hex = text[1] == 'x' || text[1] == 'X';
                unsigned first = hex ? 2 : 1;
                while (first < n && text[first] == '0') ++first;
                unsigned end = first;
                while (end < n && is_xdigit_ch(text[end])) ++end;
                unsigned digits = end - first;
                if (hex ? digits > 16 : (digits > 22 || (digits == 22 && text[first] > '1')))
                    return false;
                return bits == 64 || ts.d_val[i] <= UINT32_MAX;
            }
            unsigned digits = 0;
            while (digits < n && is_digit_ch(text[digits])) ++digits;
            if (digits > 20) return false;
            if (digits == 20) {
                const char* limit = "18446744073709551615";
                for (unsigned j = 0; j < digits; ++j) {
                    if (text[j] > limit[j]) return false;
                    if (text[j] != limit[j]) break;
                }
            }
            if (!(ts.d_flags[i] & TF_UNSIGNED) && ts.d_val[i] > INT64_MAX) return false;
        }
        return bits == 64 || ts.d_val[i] <= UINT32_MAX;
    }

    // A word read, optionally complemented or shifted by a scalar count.
    // Keep the typed loads and shifts in the backend. A cast of an integer
    // literal can establish the word width before the first shift.
    __device__ bool mask_expression(unsigned bits, bool builtin) {
        unsigned depth = 0;
        for (unsigned i = 0; i < 16; ++i) {
            uint32_t first = pos;
            bool cast = false;
            for (;;) {
                take(TK_TILDE);
                if (!take(TK_LPAREN)) break;
                Symbol* alias = lookup();
                if (kind() == TK_UNSIGNED || (alias && alias->role == Alias)) {
                    Scalar t;
                    if (!type(t) || !unsigned_word(t.kind) || word_bits(t.kind) != bits ||
                        !take(TK_RPAREN)) return false;
                    cast = true;
                    break;
                }
                if (++depth > 8) return false;
            }
            if (cast || (!builtin && kind() == TK_INT)) {
                if (!word_literal(bits)) return false;
                // Only a trailing arithmetic constant may take the
                // width of the preceding word through promotion.
                bool trailing = i && pos == first+1 && (kind() == TK_RPAREN || kind() == TK_SEMI);
                if (!cast && !trailing) {
                    unsigned flags = ts.d_flags[pos-1];
                    if (!(flags & TF_UNSIGNED) || bool(flags & (TF_LONG | TF_LLONG)) != (bits == 64))
                        return false;
                }
            } else {
                Kind t = word_operand();
                if (word_bits(t) != bits || (!builtin && !unsigned_word(t))) return false;
            }
            for (;;) {
                if (take(TK_SHL) || take(TK_SHR)) {
                    if (kind() == TK_INT) {
                        if (!word_literal(32) || ts.d_val[pos-1] >= bits) return false;
                    } else if (take(TK_LPAREN)) {
                        if (word_operand() != Kind::UInt || !take(TK_STAR) ||
                            word_operand() != Kind::UInt || !take(TK_RPAREN)) return false;
                    } else if (word_bits(word_operand()) != 32) return false;
                    if (kind() != TK_RPAREN && kind() != TK_SEMI) return false;
                }
                if (!builtin && (take(TK_MINUS) || take(TK_PLUS) || take(TK_AMP) ||
                                 take(TK_PIPE) || take(TK_CARET))) break;
                if (!depth) return true;
                if (!take(TK_RPAREN)) return false;
                --depth;
            }
        }
        return false;
    }

    __device__ bool bit_call(unsigned bits) {
        ++pos;
        return take(TK_LPAREN) && mask_expression(bits, true) && take(TK_RPAREN);
    }

    // Permit stores of constants or an integer bit-count result, and
    // bitwise updates through a writable unsigned word pointer.
    __device__ bool mask_update() {
        Kind t = word_operand(true);
        if (t == Kind::Invalid) return false;
        if (take(TK_ASSIGN)) {
            if (unsigned bits = bit_builtin(kind())) {
                if (t != Kind::Int || !bit_call(bits)) return false;
                if (take(TK_MINUS) || take(TK_PLUS)) {
                    if (!word_literal(32) || ts.d_val[pos-1] > INT32_MAX - 64 ||
                        (ts.d_flags[pos-1] & (TF_UNSIGNED | TF_LONG | TF_LLONG))) return false;
                }
            } else if (!word_literal(word_bits(t)) ||
                       (!unsigned_word(t) && ts.d_val[pos-1] > (t == Kind::Int ? INT32_MAX : INT64_MAX)))
                return false;
        } else if (!unsigned_word(t) ||
                   (!take(TK_AND_ASSIGN) && !take(TK_OR_ASSIGN) && !take(TK_XOR_ASSIGN)) ||
                   !mask_expression(word_bits(t), false)) return false;
        return take(TK_SEMI);
    }

    // A sentinel branch contains checked stores or guards a word
    // shift that must avoid using the entire word width as a count.
    __device__ bool mask_guard(unsigned globals, const Symbol& current) {
        if (!take(TK_IF) || !take(TK_LPAREN)) return false;
        Symbol* tested = lookup();
        Kind t = word_operand();
        if (!unsigned_word(t) || !take(TK_EQ)) return false;
        bool grouped = take(TK_LPAREN);
        if (!word_literal(word_bits(t))) return false;
        bool zero = !ts.d_val[pos-1];
        if ((grouped && !take(TK_RPAREN)) || !take(TK_RPAREN)) return false;
        if (take(TK_RETURN))
            return zero && tested && tested >= symbols+globals && t == Kind::UInt &&
                   take(TK_SEMI) && (kind() == TK_IF ? word_move_loop(globals, tested, current)
                                                     : word_shift_loop(globals, tested));
        if (!take(TK_LBRACE) || kind() != TK_STAR) return false;
        do { if (!mask_update()) return false; } while (kind() == TK_STAR);
        return take(TK_RETURN) && take(TK_SEMI) && take(TK_RBRACE);
    }

    // A branch may return a mask, a small constant, or a direct
    // unsigned unary call. Preserve both the cast and the complement
    // so that a negative input is converted at the source width.
    __device__ bool word_return(Kind result) {
        if (!take(TK_RETURN)) return false;
        Symbol* fn = lookup();
        if (fn && (fn->role == Function || fn->role == Definition)) {
            if (fn->cxx || fn->prototype_only || fn->variadic || fn->arity != 1 ||
                fn->type.kind != result || !unsigned_word(fn->first.kind) ||
                fn->inline_callee[1] || fn->no_return) return false;
            uint32_t callee = pos++;
            if (!take(TK_LPAREN)) return false;
            take(TK_TILDE);
            if (take(TK_LPAREN)) {
                Scalar cast;
                if (!type(cast) || cast.kind != fn->first.kind || !take(TK_RPAREN)) return false;
            }
            if (word_bits(word_operand()) != word_bits(fn->first.kind) || !take(TK_RPAREN) ||
                !take(TK_SEMI) || !mark_called(*fn, callee)) return false;
            if (fn->inline_callee[0]) use_name(callee, fn->inline_callee[0]);
            return true;
        }
        uint32_t literal = pos + (kind() == TK_TILDE);
        if (literal+1 < ts.total_tokens && ts.d_kind[literal] == TK_INT &&
            ts.d_kind[literal+1] == TK_SEMI) {
            pos = literal;
            uint32_t n;
            return shift_literal(n) && take(TK_SEMI);
        }
        return mask_expression(word_bits(result), false) && take(TK_SEMI);
    }

    __device__ bool word_branches(unsigned globals, const Symbol& fn) {
        if (fn.type.kind == Kind::Int) return partial_scan(globals, fn);
        Kind result = fn.type.kind;
        uint32_t guard = pos;
        if (!unsigned_word(result) || !take(TK_IF) || !take(TK_LPAREN)) return false;
        Symbol* tested = lookup();
        if (word_operand() == Kind::Invalid) return false;
        bool greater = take(TK_GT);
        if (!greater && !take(TK_GE) && !take(TK_LE) &&
            !take(TK_LT) && !take(TK_EQ) && !take(TK_NE)) return false;
        uint32_t n;
        if (!shift_literal(n) || !take(TK_RPAREN)) return false;
        if (greater && n == 32 && kind() == TK_IDENT)
            return wide_extract(globals, fn, guard, tested);
        if (!word_return(result)) return false;
        take(TK_ELSE);
        return word_return(result);
    }

    // A counted mask operation reads and writes exactly the element
    // named by the loop index. Keep each access in source order because
    // input and output pointers may alias or overlap.
    __device__ Kind indexed_word(unsigned globals, Symbol* counter, bool store) {
        Symbol* array = lookup();
        if (!array || array < symbols+globals || array->role != Value ||
            array->type.pointers != 1 || !unsigned_word(array->type.base) ||
            array->type.volatile_base || (store && array->type.const_mask) ||
            ts.d_kind[array->name+1] == TK_LBRACK || !take(TK_IDENT) ||
            !take(TK_LBRACK) || lookup() != counter || !take(TK_IDENT) ||
            !take(TK_RBRACK)) return Kind::Invalid;
        return array->type.base;
    }

    __device__ bool word_constant(unsigned value) {
        return word_literal(32) && ts.d_val[pos-1] == value;
    }

    // A null index denotes the first element. Otherwise the subscript
    // may select the current word, its neighbor, or the final word.
    __device__ bool word_access(Symbol* array, Symbol* index_var, TokKind offset = TK_EOF) {
        if (lookup() != array || !take(TK_IDENT) || !take(TK_LBRACK)) return false;
        if (index_var ? lookup() != index_var || !take(TK_IDENT) : !word_constant(0)) return false;
        if (offset != TK_EOF && (!take(offset) || !word_constant(1))) return false;
        return take(TK_RBRACK);
    }

    __device__ bool word_width(Kind element) {
        if (kind() == TK_INT) return word_constant(word_bits(element));
        Scalar measured;
        return take(TK_LPAREN) && take(TK_SIZEOF) && take(TK_LPAREN) && type(measured) &&
               measured.kind == element && take(TK_RPAREN) && take(TK_STAR) &&
               word_constant(8) && take(TK_RPAREN);
    }

    // Shift an array in place. Ascending loops read the next word
    // before overwriting the current one. Descending loops read the
    // previous word. The final edge store has no adjacent input.
    __device__ bool word_shift_loop(unsigned globals, Symbol* amount) {
        unsigned before = count;
        Scalar t;
        if (!take(TK_FOR) || !take(TK_LPAREN) || !type(t) || t.is_const || t.volatile_base ||
            (t.kind != Kind::UInt && t.kind != Kind::Int) || !add(Value, t) || !take(TK_ASSIGN))
            return false;
        bool reverse = t.kind == Kind::Int;
        Symbol* counter = symbols + before;
        if (!reverse && (!word_constant(0) || !take(TK_SEMI) || lookup() != counter ||
                         !take(TK_IDENT) || !take(TK_LT))) return false;
        Symbol* limit = lookup();
        if (!limit || limit < symbols+globals || limit == counter || limit == amount ||
            word_operand() != Kind::UInt || !take(TK_MINUS) || !word_constant(1) ||
            !take(TK_SEMI)) return false;
        if (reverse && (lookup() != counter || !take(TK_IDENT) || !take(TK_GT) ||
                        !word_constant(0) || !take(TK_SEMI))) return false;
        if (lookup() != counter || !take(TK_IDENT) || !take(reverse ? TK_DEC : TK_INC) ||
            !take(TK_RPAREN) || !take(TK_LBRACE)) return false;

        Symbol* array = lookup();
        Kind element = indexed_word(globals, counter, true);
        TokKind shift = reverse ? TK_SHL : TK_SHR;
        if (element == Kind::Invalid || !take(TK_ASSIGN) || !take(TK_LPAREN) ||
            !word_access(array, counter) || !take(shift) || lookup() != amount ||
            !take(TK_IDENT) || !take(TK_RPAREN) || !take(TK_PIPE) || !take(TK_LPAREN) ||
            !word_access(array, counter, reverse ? TK_MINUS : TK_PLUS) ||
            !take(reverse ? TK_SHR : TK_SHL) || !take(TK_LPAREN) || !word_width(element) ||
            !take(TK_MINUS) || lookup() != amount || !take(TK_IDENT) ||
            !take(TK_RPAREN) || !take(TK_RPAREN) || !take(TK_SEMI) || !take(TK_RBRACE))
            return false;
        pop_symbols(before);
        Symbol* edge = reverse ? nullptr : limit;
        TokKind offset = reverse ? TK_EOF : TK_MINUS;
        return word_access(array, edge, offset) && take(TK_ASSIGN) &&
               word_access(array, edge, offset) && take(shift) && lookup() == amount &&
               take(TK_IDENT) && take(TK_SEMI);
    }

    __device__ bool take_binding(const Symbol* expected) {
        return expected && lookup() == expected && take(TK_IDENT);
    }

    // Move complete words before handling a residual bit count. Both
    // loops use the same counter, so the zero fill begins exactly where
    // the overlapping copy stopped. The descending loop needs a signed
    // counter and a signed comparison with zero to exit at -1.
    __device__ bool word_move_loop(unsigned globals, Symbol* amount, const Symbol& current) {
        unsigned before = count;
        if (amount->type.is_const || !take(TK_IF) || !take(TK_LPAREN)) return false;
        Symbol* distance = lookup();
        if (!distance || distance < symbols+globals || !distance->type.is_const ||
            distance->type.volatile_base || distance->role != Value ||
            !take(TK_IDENT) || !take(TK_RPAREN) || !take(TK_LBRACE)) return false;
        Scalar t;
        if (!type(t) || t.is_const || t.volatile_base || t.kind != distance->type.kind ||
            (t.kind != Kind::Int && t.kind != Kind::UInt) || !add(Value, t) ||
            !take(TK_SEMI) || !take(TK_FOR) || !take(TK_LPAREN)) return false;
        Symbol* counter = symbols + before;
        bool reverse = t.kind == Kind::Int;
        TokKind step = reverse ? TK_DEC : TK_INC;
        if (!take_binding(counter) || !take(TK_ASSIGN)) return false;
        if (!reverse && (!word_constant(0) || !take(TK_SEMI) || !take_binding(counter) ||
                         !take(TK_LT))) return false;
        Symbol* limit = lookup();
        if (!limit || limit < symbols+globals || limit >= counter || limit == amount ||
            limit == distance || word_operand() != Kind::UInt || !take(TK_MINUS)) return false;
        if (reverse && (!word_constant(1) || !take(TK_SEMI) || !take_binding(counter) ||
                        !take(TK_GE))) return false;
        if (!take_binding(distance) || !take(TK_SEMI) || !take_binding(counter) ||
            !take(step) || !take(TK_RPAREN)) return false;

        bool block = take(TK_LBRACE);
        Symbol* array = lookup();
        Kind element = indexed_word(globals, counter, true);
        if (element == Kind::Invalid || !take(TK_ASSIGN) || !take_binding(array) ||
            !take(TK_LBRACK) || !take_binding(counter) || !take(reverse ? TK_MINUS : TK_PLUS) ||
            !take_binding(distance) || !take(TK_RBRACK) || !take(TK_SEMI) ||
            (block && !take(TK_RBRACE))) return false;

        if (!take(TK_WHILE) || !take(TK_LPAREN) || !take_binding(counter)) return false;
        if (reverse) {
            uint32_t zero;
            if (!take(TK_GE) || !shift_literal(zero) || zero) return false;
        } else if (!take(TK_LT) || !take_binding(limit)) return false;
        if (!take(TK_RPAREN)) return false;
        block = take(TK_LBRACE);
        if (!take_binding(array) || !take(TK_LBRACK) ||
            !take_binding(counter) || !take(step) || !take(TK_RBRACK) ||
            !take(TK_ASSIGN) || !word_constant(0) || !take(TK_SEMI) ||
            (block && !take(TK_RBRACE)) || !take_binding(amount) ||
            !take(TK_MOD_ASSIGN) || !word_width(element) || !take(TK_SEMI) ||
            !take(TK_RBRACE)) return false;
        pop_symbols(before);

        // Require the local quotient to use the same amount and word
        // width as the remainder. The initializer stays in the stream.
        uint32_t call = pos;
        pos = distance->name+1;
        if (!take(TK_ASSIGN) || !take_binding(amount) ||
            !take(TK_SLASH) || !word_width(element) || !take(TK_SEMI)) return false;
        pos = call;
        Symbol* fn = lookup();
        if (!fn || fn == &current || fn->role != Definition || fn->type.kind != Kind::Void ||
            fn->arity != 3 || fn->prototype_only || fn->variadic || fn->alternate ||
            fn->inline_callee[0] || fn->inline_callee[1] ||
            !same_parameter(fn->first, array->type) || fn->trailing[0].kind != Kind::UInt ||
            fn->trailing[1].kind != Kind::UInt || !take(TK_IDENT) || !take(TK_LPAREN) ||
            !take_binding(array) || !take(TK_COMMA) || !take_binding(amount) ||
            !take(TK_COMMA) || !take_binding(limit) || !take(TK_RPAREN) ||
            !take(TK_SEMI) || !mark_called(*fn, call)) return false;
        if (fn->cxx) use_name(call, fn->name);
        return true;
    }

    // Select the word containing the first or final bit. The sum in a
    // final-bit index must be grouped before division by the width.
    __device__ bool range_word(Symbol* array, Symbol* first, Symbol* length = nullptr) {
        bool pointer = take(TK_LPAREN);
        if (!take_binding(array) || (pointer && !take(TK_RPAREN)) || !take(TK_LBRACK)) return false;
        bool group = take(TK_LPAREN);
        bool bit = group && take(TK_LPAREN);
        if (!take_binding(first)) return false;
        if (length) {
            if (!group || !take(TK_PLUS) || !take_binding(length) ||
                !take(TK_MINUS) || !word_constant(1) || !take(TK_RPAREN)) return false;
            group = bit;
            bit = false;
        }
        return (!bit || take(TK_RPAREN)) && take(TK_SLASH) &&
               word_width(array->type.base) && (!group || take(TK_RPAREN)) && take(TK_RBRACK);
    }

    // A field is specified by a word array, first bit and length.
    __device__ bool field_parameters(const Symbol& fn, Symbol* array) {
        return fn.arity == 3 && array->role == Value && array->type.pointers == 1 &&
               array->type.base == Kind::UInt && !array->type.volatile_base &&
               ts.d_kind[array->name+1] == TK_COMMA &&
               array[1].role == Value && array[1].type.kind == Kind::UInt &&
               !array[1].type.volatile_base && ts.d_kind[array[1].name+1] == TK_COMMA &&
               array[2].role == Value && array[2].type.kind == Kind::UInt &&
               !array[2].type.volatile_base && ts.d_kind[array[2].name+1] == TK_RPAREN;
    }

    // A field up to one word wide may straddle two elements. Require
    // the complementary shift to be guarded by the same bit offset and
    // the mask shift to be guarded against a full-width field.
    __device__ bool extract_words(const Symbol& fn, Symbol* array) {
        Symbol* first = array+1;
        Symbol* length = array+2;
        Symbol* offset = array+3;
        Symbol* low = array+4;
        Kind word = Kind::UInt;
        if (!field_parameters(fn, array) || fn.type.kind != word ||
            offset->type.kind != word || offset->type.volatile_base ||
            low->type.kind != word || low->type.volatile_base) return false;
        uint32_t read = pos;
        pos = offset->name+1;
        if (!take(TK_ASSIGN) || !take_binding(first) || !take(TK_PERCENT) ||
            !word_width(word) || !take(TK_SEMI)) return false;
        pos = read;
        Scalar t;
        if (!range_word(array, first) || !take(TK_SHR) || !take_binding(offset) ||
            !take(TK_SEMI) || !type(t) || t.kind != word || t.volatile_base ||
            !add(Value, t) || !take(TK_ASSIGN) || !take_binding(offset) ||
            !take(TK_QUEST) || !range_word(array, first, length) || !take(TK_SHL) ||
            !take(TK_LPAREN) || !word_width(word) || !take(TK_MINUS) ||
            !take_binding(offset) || !take(TK_RPAREN) || !take(TK_COLON) ||
            !word_constant(0) || !take(TK_SEMI)) return false;
        Symbol* high = low+1;
        Symbol* combined = high+1;
        return type(t) && t.kind == word && !t.volatile_base && add(Value, t) &&
               take(TK_ASSIGN) && take_binding(low) && take(TK_PIPE) && take_binding(high) &&
               take(TK_SEMI) && take(TK_RETURN) && take_binding(length) && take(TK_NE) &&
               word_width(word) && take(TK_QUEST) && take_binding(combined) &&
               take(TK_AMP) && take(TK_LPAREN) && take(TK_LPAREN) && word_constant(1) &&
               (ts.d_flags[pos-1] & TF_UNSIGNED) && take(TK_SHL) && take_binding(length) &&
               take(TK_RPAREN) && take(TK_MINUS) && word_constant(1) && take(TK_RPAREN) &&
               take(TK_COLON) && take_binding(combined) && take(TK_SEMI);
    }

    // A double-width result starts with a call limited to one word.
    // Verify the resolved initializer against the guarded second call.
    // The cast must widen the second result before the shift.
    __device__ bool wide_extract(unsigned globals, const Symbol& fn, uint32_t guard,
                                 const Symbol* tested) {
        if (count != globals+4) return false;
        Symbol* array = symbols+globals;
        Symbol* first = array+1;
        Symbol* length = array+2;
        Symbol* out = array+3;
        Kind word = Kind::UInt;
        Scalar cast;
        if (!field_parameters(fn, array) ||
            !unsigned_word(fn.type.kind) || word_bits(fn.type.kind) != 2*word_bits(word) ||
            out->type.kind != fn.type.kind || out->type.is_const || out->type.volatile_base ||
            tested != length || !take_binding(out) || !take(TK_OR_ASSIGN) ||
            !take(TK_LPAREN) || !type(cast) ||
            cast.kind != fn.type.kind || cast.volatile_base || !take(TK_RPAREN)) return false;
        uint32_t call = pos;
        Symbol* target = lookup();
        if (!target || target->role != Definition || target->arity != 3 ||
            target->prototype_only || target->alternate || target->variadic ||
            target->inline_callee[0] || target->inline_callee[1] ||
            target->type.kind != word || !same_parameter(target->first, array->type) ||
            target->trailing[0].kind != word || target->trailing[1].kind != word) return false;
        pos = out->name+1;
        if (!take(TK_ASSIGN) || !same(pos, target->name) || !take(TK_IDENT) ||
            !take(TK_LPAREN) || !take_binding(array) || !take(TK_COMMA) ||
            !take_binding(first) || !take(TK_COMMA)) return false;
        bool grouped = take(TK_LPAREN);
        for (unsigned i = 0; i < 2; ++i) {
            if (i && !take(TK_QUEST)) return false;
            bool arg = take(TK_LPAREN);
            if (!take_binding(length) || (arg && !take(TK_RPAREN)) ||
                !take(i ? TK_COLON : TK_LT)) return false;
            bool width = take(TK_LPAREN);
            if (!word_constant(32) || (width && !take(TK_RPAREN))) return false;
        }
        if ((grouped && !take(TK_RPAREN)) || !take(TK_RPAREN) || !take(TK_SEMI) || pos != guard)
            return false;
        pos = call;
        if (!take(TK_IDENT) || !take(TK_LPAREN) || !take_binding(array) || !take(TK_COMMA) ||
            !take_binding(first) || !take(TK_PLUS) || !word_width(word) || !take(TK_COMMA) ||
            !take_binding(length) || !take(TK_MINUS) || !word_width(word) ||
            !take(TK_RPAREN) || !take(TK_SHL) || !word_width(word) || !take(TK_SEMI) ||
            !take(TK_RETURN) || !take_binding(out) || !take(TK_SEMI) ||
            !mark_called(*target, call)) return false;
        if (target->cxx) use_name(call, target->name);
        return true;
    }

    // Finite integer expressions with a single indexed read or compound
    // store. A dynamic shift must use the checked offset or a remainder
    // modulo the element width. Keep conditional arms and all operations
    // in the token stream for ordinary short-circuit code generation.
    __device__ bool range_expression(Symbol* array, Symbol* first, Symbol* offset,
                                     Symbol* span, bool test) {
        uint32_t begin = pos;
        unsigned depth = 0, question = 0, shifts = 0;
        bool operand = true, accessed = false, shifted = false;
        Kind element = array->type.base;
        for (unsigned i = 0; i < 192; ++i) {
            if (operand) {
                bool unary = take(TK_TILDE) || take(TK_BANG);
                bool grouped = kind() == TK_LPAREN && pos+2 < ts.total_tokens &&
                               ts.d_kind[pos+1] == TK_IDENT && ts.d_kind[pos+2] == TK_RPAREN;
                if (grouped) ++pos;
                bool pointer = lookup() == array;
                if (grouped) --pos;
                if (pointer) {
                    if (accessed || (!test && (unary ||
                        (pos != begin && ts.d_kind[pos-1] != TK_LPAREN))) ||
                        !range_word(array, first)) return false;
                    accessed = true;
                    if (!test) {
                        if (!take(TK_AND_ASSIGN) && !take(TK_OR_ASSIGN) && !take(TK_XOR_ASSIGN))
                            return false;
                        continue;
                    }
                } else if (take(TK_LPAREN)) {
                    if (spelling("static_cast")) {
                        // A grouped discard followed by a zero result.
                        uint32_t cast = pos;
                        if (!depth || unary || ts.d_kind[cast-2] != TK_LPAREN ||
                            !take(TK_IDENT) || !take(TK_LT) || !take(TK_VOID) || !take(TK_GT) ||
                            !take(TK_LPAREN) || !word_constant(0) || !take(TK_RPAREN) ||
                            !take(TK_RPAREN) || !take(TK_COMMA) || !word_constant(0) ||
                            kind() != TK_RPAREN) return false;
                        ts.d_kind[cast] = TK_EXTENSION;
                        ts.d_kind[cast+1] = TK_LPAREN;
                        ts.d_kind[cast+3] = TK_RPAREN;
                    } else {
                        if (++depth > 16) return false;
                        continue;
                    }
                } else if (kind() == TK_INT) {
                    if (!word_literal(word_bits(element)) ||
                        (ts.d_val[pos-1] > 1 && ts.d_val[pos-1] != word_bits(element))) return false;
                } else {
                    Symbol* value = lookup();
                    if ((value != first && value != offset && value != span) || !take(TK_IDENT))
                        return false;
                }
                operand = false;
                continue;
            }

            // Higher-precedence arithmetic would change the shift count.
            if (shifted && (kind() == TK_PLUS || kind() == TK_MINUS ||
                            kind() == TK_SLASH || kind() == TK_PERCENT)) return false;
            shifted = false;
            unsigned level = 1u << depth;
            if (shifts & level) {
                if (!take(TK_PERCENT) || !word_width(element) || kind() != TK_RPAREN) return false;
                shifts &= ~level;
                shifted = true;
            }
            if (depth && take(TK_RPAREN)) {
                if (question & level) return false;
                --depth;
            } else if (take(TK_SLASH) || take(TK_PERCENT)) {
                if (!word_width(element)) return false;
            } else if (take(TK_SHL) || take(TK_SHR)) {
                if (take_binding(offset)) {
                    shifted = true;
                    continue;
                }
                if (kind() != TK_LPAREN) return false;
                shifts |= level << 1;
                operand = true;
            } else if (take(TK_QUEST)) {
                if (question & level) return false;
                question |= level;
                operand = true;
            } else if (take(TK_COLON)) {
                if (!(question & level)) return false;
                question &= ~level;
                operand = true;
            } else if (take(TK_PLUS) || take(TK_MINUS) || take(TK_AMP) || take(TK_PIPE) ||
                       take(TK_CARET) || take(TK_EQ) || take(TK_NE)) operand = true;
            else return accessed && !depth && !question && !shifts && take(test ? TK_RPAREN : TK_SEMI);
        }
        return false;
    }

    // Each iteration advances by min(bits left in word, bits left in
    // range). Check all four operands of the conditional, including the
    // repeated uses, before allowing the span to advance the counter.
    __device__ bool range_loop(unsigned globals, const Symbol& fn) {
        bool test = fn.type.kind == Kind::Bool;
        if ((!test && fn.type.kind != Kind::Void) || fn.arity != 3 || count != globals+3)
            return false;
        Symbol* array = symbols+globals;
        Symbol* first = array+1;
        Symbol* last = array+2;
        Kind element = array->type.base;
        if (array->role != Value || array->type.pointers != 1 || element != Kind::UInt ||
            ts.d_kind[array->name+1] != TK_COMMA || ts.d_kind[first->name+1] != TK_COMMA ||
            ts.d_kind[last->name+1] != TK_RPAREN || array->type.volatile_base ||
            (!test && array->type.const_mask) || first->type.is_const ||
            !take(TK_WHILE) || !take(TK_LPAREN) ||
            lookup() != first || word_operand() != Kind::Int || !take(TK_LE) ||
            lookup() != last || word_operand() != Kind::Int ||
            !take(TK_RPAREN) || !take(TK_LBRACE)) return false;
        unsigned before = count;
        Scalar t;
        if (!type(t) || t.kind != Kind::UInt || t.volatile_base || !add(Value, t) ||
            !take(TK_ASSIGN) || !take_binding(first) || !take(TK_PERCENT) ||
            !word_width(element) || !take(TK_SEMI)) return false;
        Symbol* offset = symbols+before;
        if (!type(t) || t.kind != Kind::UInt || t.volatile_base || !add(Value, t) ||
            !take(TK_ASSIGN) || !take(TK_LPAREN)) return false;
        Symbol* span = offset+1;
        for (unsigned i = 0; i < 2; ++i) {
            if ((i && !take(TK_QUEST)) || !take(TK_LPAREN) || !word_width(element) ||
                !take(TK_MINUS) || !take_binding(offset) || !take(TK_RPAREN) ||
                !take(i ? TK_COLON : TK_LT) || !take(TK_LPAREN) || !take_binding(last) ||
                !take(TK_MINUS) || !take_binding(first) || !take(TK_PLUS) ||
                !word_constant(1) || !take(TK_RPAREN)) return false;
        }
        if (!take(TK_RPAREN) || !take(TK_SEMI) ||
            (test && (!take(TK_IF) || !take(TK_LPAREN))) ||
            !range_expression(array, first, offset, span, test)) return false;
        if (test) {
            if (!take(TK_RETURN) || (!spelling("true") && !spelling("false"))) return false;
            ts.d_val[pos] = spelling("true");
            ts.d_kind[pos++] = TK_INT;
            if (!take(TK_SEMI)) return false;
        }
        if (!take_binding(first) || !take(TK_ADD_ASSIGN) || !take_binding(span) ||
            !take(TK_SEMI) || !take(TK_RBRACE)) return false;
        pop_symbols(before);
        return true;
    }

    // Resolve an unsigned unary operation on a loaded word. Only a
    // direct definition with an unambiguous ABI is callable here.
    __device__ bool word_query(Symbol* target) {
        uint32_t call = pos;
        if (!target || target->role != Definition || target->arity != 1 ||
            target->prototype_only || target->alternate || target->variadic ||
            target->inline_callee[0] || target->inline_callee[1] ||
            target->first.kind != Kind::UInt || target->type.kind != Kind::UInt ||
            !take_binding(target) || !take(TK_LPAREN) || !mark_called(*target, call))
            return false;
        if (target->cxx) use_name(call, target->name);
        return true;
    }

    // Clamp the shift to the width of an unsigned word. Both the
    // full-width test and the shift use the same remaining bit count.
    __device__ bool partial_mask(Symbol* limit, Symbol* counter) {
        if (!take(TK_LPAREN)) return false;
        for (unsigned i = 0; i < 2; ++i) {
            if (!take(TK_LPAREN) || !take_binding(limit) ||
                (counter && (!take(TK_MINUS) || !take_binding(counter) ||
                             !take(TK_STAR) || !word_width(Kind::UInt))) ||
                !take(TK_RPAREN)) return false;
            if (!i && (!take(TK_EQ) || !word_width(Kind::UInt) || !take(TK_QUEST) ||
                       !take(TK_LPAREN) || !take(TK_TILDE) || !word_constant(0) ||
                       !take(TK_RPAREN) || !take(TK_COLON) || !take(TK_LPAREN) ||
                       !word_constant(1) || !(ts.d_flags[pos-1] & TF_UNSIGNED) ||
                       !take(TK_SHL) || !take(TK_LPAREN))) return false;
        }
        return take(TK_AMP) && word_constant(31) && take(TK_RPAREN) &&
               take(TK_RPAREN) && take(TK_MINUS) && word_constant(1) && take(TK_RPAREN);
    }

    // Process whole words until the limit enters the current word.
    // The masked contribution must be followed by a loop exit.
    __device__ bool prefix_loop(unsigned globals, const Symbol& fn, Symbol* counter, Symbol* bound) {
        if (count != globals+5 || fn.type.kind != Kind::UInt) return false;
        Symbol* array = symbols+globals;
        Symbol* limit = array+1;
        Symbol* sum = array+3;
        if (!field_parameters(fn, array) || bound != array+2 || sum->type.kind != Kind::UInt ||
            sum->type.is_const || sum->type.volatile_base) return false;
        uint32_t body = pos;
        pos = sum->name+1;
        if (!take(TK_ASSIGN) || !word_constant(0) || !take(TK_SEMI)) return false;
        pos = body;
        if (!take(TK_IF) || !take(TK_LPAREN) || !take(TK_LPAREN) || !take_binding(counter) ||
            !take(TK_PLUS) || !word_constant(1) || !take(TK_RPAREN) || !take(TK_STAR) ||
            !word_width(Kind::UInt) || !take(TK_LE) || !take_binding(limit) ||
            !take(TK_RPAREN) || !take(TK_LBRACE) || !take_binding(sum) ||
            !take(TK_ADD_ASSIGN)) return false;
        Symbol* target = lookup();
        return word_query(target) && word_access(array, counter) && take(TK_RPAREN) &&
               take(TK_SEMI) && take(TK_RBRACE) && take(TK_ELSE) && take(TK_LBRACE) &&
               take_binding(sum) && take(TK_ADD_ASSIGN) && word_query(target) &&
               word_access(array, counter) && take(TK_AMP) && partial_mask(limit, counter) &&
               take(TK_RPAREN) && take(TK_SEMI) && take(TK_BREAK) && take(TK_SEMI) &&
               take(TK_RBRACE) && take(TK_RBRACE);
    }

    __device__ bool scan_parameters(const Symbol& fn, Symbol* array) {
        return fn.arity == 2 && array->role == Value && array->type.pointers == 1 &&
               array->type.base == Kind::UInt && !array->type.volatile_base &&
               ts.d_kind[array->name+1] == TK_COMMA && array[1].role == Value &&
               array[1].type.kind == Kind::Int && !array[1].type.volatile_base &&
               ts.d_kind[array[1].name+1] == TK_RPAREN;
    }

    // Search the partial final word before passing the remaining whole
    // words to a matching two-argument scan. Keep the access conditional
    // so an aligned limit never reads the element beyond the array.
    __device__ bool partial_scan(unsigned globals, const Symbol& fn) {
        if (count != globals+4 || !scan_parameters(fn, symbols+globals)) return false;
        Symbol* array = symbols+globals;
        Symbol* limit = array+1;
        Symbol* words = array+2;
        Symbol* tail = array+3;
        uint32_t guard = pos;
        for (unsigned i = 0; i < 2; ++i) {
            Symbol* local = words+i;
            pos = local->name+1;
            if (local->type.kind != Kind::Int || local->type.volatile_base ||
                !take(TK_ASSIGN) || !take_binding(limit) || !take(i ? TK_PERCENT : TK_SLASH) ||
                !word_width(Kind::UInt) || !take(TK_SEMI)) return false;
        }
        Scalar t;
        if (pos != guard || !take(TK_IF) || !take(TK_LPAREN) || !take_binding(tail) ||
            !take(TK_RPAREN) || !take(TK_LBRACE) || !type(t) || t.kind != Kind::UInt ||
            t.volatile_base || !add(Value, t)) return false;
        Symbol* masked = tail+1;
        if (!take(TK_ASSIGN) || !word_access(array, words) || !take(TK_AMP) ||
            !partial_mask(tail, nullptr) || !take(TK_SEMI) || !take(TK_IF) ||
            !take(TK_LPAREN) || !take_binding(masked) || !take(TK_RPAREN) || !take(TK_RETURN) ||
            !word_query(lookup()) || !take_binding(masked) || !take(TK_RPAREN) ||
            !take(TK_PLUS) || !take_binding(words) || !take(TK_STAR) ||
            !word_width(Kind::UInt) || !take(TK_SEMI) || !take(TK_RBRACE)) return false;
        pop_symbols(globals+4);
        if (!take(TK_RETURN)) return false;
        uint32_t call = pos;
        Symbol* target = lookup();
        if (!target || target->role != Definition || target == &fn || target->arity != 2 ||
            target->prototype_only || target->alternate || target->variadic ||
            target->inline_callee[0] || target->inline_callee[1] ||
            target->type.kind != Kind::Int || !same_parameter(target->first, array->type) ||
            target->trailing[0].kind != Kind::Int || !take(TK_IDENT) || !take(TK_LPAREN) ||
            !take_binding(array) || !take(TK_COMMA) || !take_binding(words) ||
            !take(TK_RPAREN) || !take(TK_SEMI) || !mark_called(*target, call)) return false;
        if (target->cxx) use_name(call, target->name);
        return true;
    }

    // Search for the first nonzero array element in traversal order.
    // A signed counter allows the descending loop to terminate at -1.
    __device__ bool scan_loop(unsigned globals, const Symbol& fn, Symbol* counter) {
        if (count != globals+3 || !scan_parameters(fn, symbols+globals)) return false;
        Symbol* array = symbols+globals;
        Symbol* size = array+1;
        bool reverse = take_binding(size);
        uint32_t n;
        if ((reverse && !take(TK_MINUS)) || !shift_literal(n) || n != unsigned(reverse) ||
            !take(TK_SEMI) || !take_binding(counter)) return false;
        if (reverse) {
            if (!take(TK_GE) || !shift_literal(n) || n) return false;
        } else if (!take(TK_LT) || !take_binding(size)) return false;
        if (!take(TK_SEMI) || !take_binding(counter) || !take(reverse ? TK_DEC : TK_INC) ||
            !take(TK_RPAREN) || !take(TK_LBRACE) || !take(TK_IF) || !take(TK_LPAREN) ||
            !word_access(array, counter) || !take(TK_RPAREN) || !take(TK_RETURN)) return false;
        if (fn.type.kind == Kind::Bool) {
            if (!spelling("false") && !spelling("true")) return false;
            ts.d_val[pos] = spelling("true");
            ts.d_kind[pos++] = TK_INT;
        } else {
            if (fn.type.kind != Kind::Int) return false;
            if (take(TK_BUILTIN_FFS)) {
                if (!take(TK_LPAREN)) return false;
            } else if (!word_query(lookup())) return false;
            if (!word_access(array, counter) || !take(TK_RPAREN) || !take(TK_PLUS) ||
                !word_width(Kind::UInt) || !take(TK_STAR) || !take_binding(counter)) return false;
        }
        return take(TK_SEMI) && take(TK_RBRACE);
    }

    __device__ bool counted_mask_loop(unsigned globals, const Symbol& fn, Symbol* counter) {
        if (counter->type.kind != Kind::UInt || !word_literal(32) || ts.d_val[pos-1] ||
            !take(TK_SEMI) || lookup() != counter || !take(TK_IDENT) ||
            !take(TK_LT)) return false;
        Symbol* bound = lookup();
        if (!bound || bound < symbols+globals || bound == counter ||
            word_operand() != Kind::UInt || !take(TK_SEMI)) return false;
        bool prefix = take(TK_INC);
        if (lookup() != counter || !take(TK_IDENT) || (!prefix && !take(TK_INC)) ||
            !take(TK_RPAREN)) return false;
        bool block = take(TK_LBRACE);
        if (block && kind() == TK_IF) return prefix_loop(globals, fn, counter, bound);
        Kind element = indexed_word(globals, counter, true);
        if (element == Kind::Invalid || !take(TK_ASSIGN)) return false;
        take(TK_TILDE);
        if (indexed_word(globals, counter, false) != element) return false;
        if (take(TK_AMP) || take(TK_PIPE) || take(TK_CARET)) {
            take(TK_TILDE);
            if (indexed_word(globals, counter, false) != element) return false;
        }
        return take(TK_SEMI) && (!block || take(TK_RBRACE));
    }

    // An unsigned word and its bit index live only in the for scope.
    // The comma condition assigns the index before testing the word.
    // Clearing its lowest set bit bounds the number of iterations.
    __device__ bool bit_loop(uint32_t globals, const Symbol& fn) {
        unsigned before = count;
        Scalar t;
        if (!take(TK_FOR) || !take(TK_LPAREN) || !type(t) ||
            (t.kind != Kind::Int && !unsigned_word(t.kind)) || t.is_const ||
            t.volatile_base || !add(Value, t) || !take(TK_ASSIGN)) return false;
        Symbol* word = symbols + before;
        if (t.kind == Kind::Int || kind() == TK_INT) {
            if (t.kind == Kind::Int ? !scan_loop(globals, fn, word)
                                    : !counted_mask_loop(globals, fn, word)) return false;
            pop_symbols(before);
            return true;
        }
        bool parens = take(TK_LPAREN);
        if (lookup() == word || word_operand() != t.kind || (parens && !take(TK_RPAREN)) ||
            !take(TK_COMMA) || !add(Value, t) || !take(TK_SEMI)) return false;
        Symbol* index_var = word + 1;
        bool grouped = take(TK_LPAREN);
        bool wrapped = grouped && take(TK_LPAREN);
        if (lookup() != index_var || !take(TK_IDENT) || (wrapped && !take(TK_RPAREN)) ||
            !take(TK_ASSIGN) || !take(t.kind == Kind::UInt ? TK_BUILTIN_FFS : TK_BUILTIN_FFSLL) ||
            !take(TK_LPAREN) || lookup() != word || !take(TK_IDENT) || !take(TK_RPAREN)) return false;
        uint32_t n;
        if (take(TK_MINUS) && (!shift_literal(n) || n != 1)) return false;
        if (!take(TK_COMMA) || lookup() != word || !take(TK_IDENT) ||
            (grouped && !take(TK_RPAREN)) || !take(TK_SEMI) ||
            lookup() != word || !take(TK_IDENT) || !take(TK_AND_ASSIGN) ||
            lookup() != word || !take(TK_IDENT) || !take(TK_MINUS) || !word_literal(word_bits(t.kind)) ||
            ts.d_val[pos-1] != 1 || !take(TK_RPAREN)) return false;
        bool block = take(TK_LBRACE);
        Symbol* out = lookup();
        if (!out || out < symbols+globals || out >= word || out->type.is_const ||
            word_operand() != t.kind ||
            (!take(TK_OR_ASSIGN) && !take(TK_AND_ASSIGN) && !take(TK_XOR_ASSIGN)) ||
            !mask_expression(word_bits(t.kind), false) || !take(TK_SEMI) ||
            (block && !take(TK_RBRACE))) return false;
        pop_symbols(before);
        return true;
    }

    __device__ bool same_parameter(Scalar a, Scalar b) const {
        a.restricted = b.restricted = false;
        return a.same_as(b);
    }

    // Only nonvolatile parameter reads can be repeated in the substituted
    // conditional. The two branch functions must remain visible here.
    __device__ bool state_call(const Symbol& fn, Scalar target, Use use) {
        if (use == ReturnVoid || (use == NeedValue && !target.same_as(fn.type))) return false;
        for (unsigned i = 0; i < 3; ++i) {
            if (i && !take(TK_COMMA)) return false;
            Symbol* arg = lookup();
            if (!arg || arg->role != Value || !same_parameter(arg->type, i ? fn.trailing[i-1] : fn.first) ||
                (ts.d_kind[arg->name+1] != TK_COMMA && ts.d_kind[arg->name+1] != TK_RPAREN) ||
                !take(TK_IDENT)) return false;
        }
        if (!take(TK_RPAREN) || !take(TK_SEMI)) return false;
        if (!optimize) return true;
        uint32_t end = pos, body = fn.inline_callee[1];
        pos = body+5;
        if (lookup() != lookup_in(0)) return false;
        pos = body+16;
        if (lookup() != lookup_in(0)) return false;
        pos = end;
        ts.d_flags[end-2] = state_marker << 8;
        ts.d_val[end-2] = body;
        ++state_calls;
        return true;
    }

    // Undo one pointer layer, preserving the const on the pointed-to
    // object. This also checks the required target of array decay.
    __device__ bool element_type(Scalar& t) const {
        if (!t.pointers || t.restricted) return false;
        --t.pointers;
        t.is_const = (t.const_mask >> t.pointers) & 1u;
        t.const_mask &= (1u << t.pointers) - 1;
        if (!t.pointers) {
            t.kind = t.base;
            t.base = Kind::Invalid;
            if (t.kind == Kind::Void || t.kind == Kind::Invalid) return false;
        }
        return true;
    }

    __device__ bool object_index(unsigned bound) {
        if (!take(TK_LBRACK)) return false;
        if (kind() == TK_INT) {
            if (!integer() || ts.d_len[pos-1] > 16 || (bound && ts.d_val[pos-1] >= bound)) return false;
        } else {
            Symbol* index = lookup();
            if (!index || index->role != Value || index->type.kind < Kind::Bool ||
                index->type.kind > Kind::ULongLong || ts.d_kind[index->name+1] == TK_LBRACK ||
                !take(TK_IDENT)) return false;
        }
        return take(TK_RBRACK);
    }

    __device__ bool external_size(const Symbol& obj, unsigned& bytes) {
        ++pos;
        Scalar value = obj.type;
        bool array = obj.role == ExternalArray;
        unsigned extent = array ? obj.label : 1;
        if (kind() == TK_LBRACK) {
            if ((!array && !element_type(value)) || !object_index(array ? obj.label : 0)) return false;
            extent = 1;
        }
        bytes = extent * scalar_layout(value);
        return bytes != 0;
    }

    __device__ bool external_read(const Symbol& obj, Scalar target) {
        Scalar value = obj.type;
        bool array = obj.role == ExternalArray;
        if (kind() == TK_LBRACK) {
            if ((!array && !element_type(value)) || !object_index(array ? obj.label : 0)) return false;
        } else if (array) {
            return element_type(target) && value.same_as(target) && take(TK_SEMI);
        }
        // Lvalue-to-rvalue conversion removes only top-level qualifiers.
        value.is_const = target.is_const = false;
        return value.same_as(target) && take(TK_SEMI);
    }

    __device__ bool expression(Use use = NeedValue, Scalar target = {}, bool no_calls = false,
                               bool runtime = true) {
        if (kind() == TK_LPAREN && pos+2 < ts.total_tokens && ts.d_kind[pos+1] == TK_UNSIGNED &&
            ts.d_kind[pos+2] == TK_RPAREN)
            return !no_calls && use == NeedValue && target.kind == Kind::UInt &&
                   enum_expression(nullptr) && take(TK_SEMI);
        if (target.kind == Kind::NullPtr || (target.pointers && spelling("nullptr")))
            return null_literal() && take(TK_SEMI);
        // An unscoped enumerator converts directly to an integer result.
        // Retain its identifier so the backend resolves the actual value.
        Enumerator item;
        if (enum_heads && kind() == TK_IDENT && enumerator(pos, item) && !lookup()) {
            if (use != NeedValue || target.kind < Kind::Bool || target.kind > Kind::ULongLong) return false;
            ++pos;
            return take(TK_SEMI);
        }
        const uint32_t start = pos;
        bool void_call = false;
        int remaining[32]; // -1 grouping, -2 builtin_expect, positive call arity
        unsigned depth = 0;
        uint64_t question = 0;
        bool operand = true, dereference = false, pointer_op = false;
        for (;;) {
            TokKind k = kind();
            if (operand) {
                if (k == TK_PLUS || k == TK_MINUS || k == TK_STAR || k == TK_AMP ||
                    k == TK_BANG || k == TK_TILDE) {
                    dereference = k == TK_STAR;
                    pointer_op |= dereference || k == TK_AMP;
                    ++pos;
                    continue;
                }
                bool parens = k == TK_LPAREN && pos+3 < ts.total_tokens &&
                    ts.d_kind[pos+1] == TK_IDENT && ts.d_kind[pos+2] == TK_RPAREN &&
                    ts.d_kind[pos+3] == TK_ARROW;
                if (parens || (k == TK_IDENT && pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_ARROW)) {
                    uint32_t base = pos;
                    bool writable = false;
                    if (!member(parens, writable)) return false;
                    if (take(TK_ASSIGN)) {
                        // A parenthesized store through a dereferenced byte pointer.
                        if (!writable || !dereference || !depth || remaining[depth-1] != -1 ||
                            base < 2 || ts.d_kind[base-2] != TK_LPAREN) return false;
                        dereference = false;
                        continue;
                    }
                } else if (unsigned bits = bit_builtin(k)) {
                    if (pointer_op || use != NeedValue || !word_bits(target.kind) || !bit_call(bits))
                        return false;
                } else if (k == TK_BUILTIN_BSWAP16 || k == TK_BUILTIN_BSWAP32 || k == TK_BUILTIN_BSWAP64) {
                    ++pos;
                    if (!take(TK_LPAREN)) return false;
                    Symbol* arg = lookup();
                    if (!arg || arg->role != Value || ts.d_kind[arg->name+1] == TK_LBRACK) return false;
                    Kind t = arg->type.kind;
                    if (k == TK_BUILTIN_BSWAP16 ? t != Kind::UShort :
                        k == TK_BUILTIN_BSWAP32 ? t != Kind::UInt : t != Kind::ULong && t != Kind::ULongLong)
                        return false;
                    ++pos;
                    if (!take(TK_RPAREN)) return false;
                } else if (take(TK_BUILTIN_EXPECT)) {
                    if (depth == 32 || !take(TK_LPAREN)) return false;
                    remaining[depth++] = -2;
                    dereference = false;
                    continue;
                } else if (take(TK_LPAREN)) {
                    dereference = false;
                    if (kind() == TK_UNSIGNED) {
                        Scalar cast;
                        if (!type(cast) || !take(TK_RPAREN) ||
                            (cast.kind != Kind::UChar && !(cast.pointers == 1 && cast.base == Kind::UChar)))
                            return false;
                        continue;
                    }
                    if (depth == 32) return false;
                    remaining[depth++] = -1;
                    continue;
                } else if (k == TK_SIZEOF || (k == TK_IDENT && spelling("alignof"))) {
                    bool alignment = k != TK_SIZEOF;
                    if (alignment) ts.d_kind[pos] = TK_ALIGNOF;
                    ++pos;
                    if (!take(TK_LPAREN)) return false;
                    Symbol* s = lookup();
                    if (!alignment && s && (s->role == ExternalArray || (s->role == Value && s->start))) {
                        unsigned bytes;
                        if (!external_size(*s, bytes)) return false;
                    } else if (!alignment && s && (s->role == Value || s->role == ThreadValue)) ++pos;
                    else {
                        Scalar measured;
                        if (!layout_type(measured, true) || measured.kind == Kind::Void) return false;
                    }
                    if (!take(TK_RPAREN)) return false;
                } else if (k == TK_IDENT && (spelling("true") || spelling("false"))) {
                    ts.d_val[pos] = spelling("true");
                    ts.d_kind[pos++] = TK_INT;
                } else if (k == TK_IDENT && spelling("__builtin_is_constant_evaluated")) {
                    ++pos;
                    if (!runtime || !evaluate_query(false)) return false;
                } else if (k == TK_IDENT) {
                    const uint32_t qualified_start = pos;
                    Symbol* s = resolve();
                    if (s && constant_role(s->role)) {
                        Kind type;
                        uint32_t value;
                        if (qualified_start != start || use != NeedValue || !constant_read(*s, type, value) ||
                            target.kind != type || kind() != TK_SEMI) return false;
                        for (uint32_t i = start; i < pos-1; ++i) ts.d_kind[i] = TK_EXTENSION;
                        ts.d_kind[pos-1] = TK_INT;
                        ts.d_val[pos-1] = value;
                        ts.d_flags[pos-1] = type == Kind::UInt ? TF_UNSIGNED : 0;
                        return take(TK_SEMI);
                    }
                    if (s && s->nonempty && pos+2 < ts.total_tokens && ts.d_kind[pos+1] == TK_LPAREN &&
                        ts.d_kind[pos+2] != TK_RPAREN) s = &symbols[s->nonempty-1];
                    if (!s || s->role == Namespace || s->role == InlineNamespace ||
                        s->role == Alias || s->role == Opaque || s->role == Record ||
                        s->role == VaList || s->role == CallbackType || s->role == EnumType ||
                        s->role == ScopedEnum || s->role == TypeTrait || s->role == TraitAlias ||
                        s->role == ClassTemplate || s->role == ClassAlias || s->role == IncompleteClass ||
                        s->role == OffsetClass || s->role == OffsetAlias || s->role == OffsetLocal ||
                        s->type.by_value() || s->type.kind == Kind::NullPtr || s->prototype_only) return false;
                    ++pos;
                    if (s->role == ExternalArray || (s->role == Value && s->start &&
                        (kind() == TK_LBRACK || (s->type.pointers && qualified_start == start && kind() == TK_SEMI))))
                        return qualified_start == start && use == NeedValue && external_read(*s, target);
                    if (s->role == EnumConversion)
                        return !no_calls && qualified_start == start && use != ReturnVoid &&
                               enum_conversion(*s, pos-1, use == Discard ? Kind::Void : target.kind,
                                               use == Discard) && take(TK_SEMI);
                    if (s->role == EnumDispatch)
                        return !no_calls && qualified_start == start && use == NeedValue &&
                               enum_dispatch_call(*s, pos-1, target.kind);
                    if (s->role == InlineRedirect)
                        return runtime && !no_calls && qualified_start == start &&
                               redirect_call(*s, pos-1, use, target);
                    if (s->role == InlineInteger) {
                        if (!runtime || use == ReturnVoid || target.pointers || !empty_args()) return false;
                        // Keep the call's parentheses. The result is a signed
                        // int even in an enclosing expression of another type.
                        offset_token(pos-3, TK_LPAREN, pos-2);
                        offset_token(pos-2, TK_INT, s->start);
                        ts.d_val[pos-2] = ts.d_val[s->start];
                    } else if (s->role == ConstantQuery) {
                        if ((!runtime && !s->start) || !evaluate_query(false, s)) return false;
                    } else if (s->role == Value || s->role == ThreadValue) {
                        if (take(TK_LBRACK) && (!integer() || !take(TK_RBRACK))) return false;
                    } else {
                        const uint32_t callee = pos - 1;
                        if (no_calls || (s->must_use && use == Discard && !depth)) return false;
                        if (!s->scope_id && dev_streq_cstr(ts.d_src + s->off, s->len, "main")) return false;
                        if (s->type.kind == Kind::Void) {
                            if (use == NeedValue || qualified_start != start) return false;
                            // Keep a standalone call as the first token of its
                            // statement for the backend's noreturn analysis.
                            if (use == Discard)
                                for (uint32_t i = start; i < callee; ++i) ts.d_kind[i] = TK_SEMI;
                            void_call = true;
                        }
                        if (!take(TK_LPAREN)) return false;
                        if (s->role == UnaryOverload)
                            return qualified_start == start && use == NeedValue && unary_call(s, callee, target);
                        if (!mark_called(*s, callee)) return false;
                        if (!s->cxx && s->inline_callee[1] && s->arity == 1)
                            return qualified_start == start && guarded_call(*s, callee, target, use);
                        if (!s->cxx && s->inline_callee[1] && s->arity == 3)
                            return qualified_start == start && state_call(*s, target, use);
                        if (!s->cxx && s->inline_callee[0]) use_name(callee, s->inline_callee[0]);
                        if (s->first.kind == Kind::Named)
                            return qualified_start == start && enum_call(*s, use, target);
                        if (s->records || (!s->cxx && (s->tag_id & tagged_contract)))
                            return qualified_start == start && record_call(*s, use, target);
                        if (s->alternate)
                            return qualified_start == start && overload_call(*s, callee, use, target);
                        if (s->cxx) use_name(callee, s->inline_callee[0] ? s->inline_callee[0] : s->name);
                        if (s->cxx && s->array_parameter) {
                            // For adjusted signatures require exact argument
                            // types, retaining every inner const qualifier.
                            if (s->arity > 3 || qualified_start != start ||
                                (use == ReturnVoid && s->type.kind != Kind::Void) ||
                                (use == NeedValue && !target.same_as(s->type))) return false;
                            for (unsigned i = 0; i < s->arity; ++i) {
                                if (i && !take(TK_COMMA)) return false;
                                Symbol* arg = lookup();
                                if (!arg || arg->role != Value || ts.d_kind[arg->name+1] == TK_LBRACK)
                                    return false;
                                Scalar expected = i ? s->trailing[i-1] : s->first;
                                Scalar actual = arg->type;
                                actual.is_const = expected.is_const;
                                if (!same_parameter(actual, expected) || !take(TK_IDENT)) return false;
                            }
                            return take(TK_RPAREN) && take(TK_SEMI);
                        }
                        if (s->first.kind == Kind::NullPtr) {
                            if (!null_literal()) return false;
                        } else if (s->arity) {
                            if (depth == 32) return false;
                            remaining[depth++] = int(s->arity);
                            continue;
                        }
                        if (!take(TK_RPAREN)) return false;
                    }
                } else if (k == TK_CHAR) {
                    const char* p = ts.d_src + ts.d_off[pos];
                    unsigned n = ts.d_len[pos];
                    if (n < 3 || p[0] != '\'' || p[n-1] != '\'') return false;
                    if (n == 3) {
                        if (p[1] == '\\' || p[1] < 32 || p[1] > 126) return false;
                    } else if (n != 4 || p[1] != '\\' ||
                               !(p[2] == 'n' || p[2] == 't' || p[2] == 'r' || p[2] == '0')) return false;
                    ++pos;
                } else if (!integer() && !floating()) return false;
                operand = false;
                dereference = pointer_op = false;
            } else if (!depth && (void_call || use == ReturnVoid)) {
                return void_call && take(TK_SEMI);
            } else if (take(TK_QUEST)) {
                if (question & (1ull << depth)) return false;
                question |= 1ull << depth;
                operand = true;
            } else if (take(TK_COLON)) {
                if (!(question & (1ull << depth))) return false;
                question &= ~(1ull << depth);
                operand = true;
            } else if (depth && take(TK_RPAREN)) {
                if (question & (1ull << depth)) return false;
                int pending = remaining[--depth];
                if (pending > 1 || pending == -2) return false;
            } else if (depth && take(TK_COMMA)) {
                if (question & (1ull << depth)) return false;
                if (remaining[depth-1] == -2) {
                    if (!integer() || ts.d_val[pos-1] > 1 || !take(TK_RPAREN)) return false;
                    --depth;
                } else {
                    if (--remaining[depth-1] < 1) return false;
                    operand = true;
                }
            } else if (k == TK_AMP || k == TK_STAR || k == TK_PLUS || k == TK_MINUS ||
                       (k >= TK_SLASH && k <= TK_LOR)) {
                ++pos;
                operand = true;
            } else return depth == 0 && !question && take(TK_SEMI);
        }
    }

    // Generated wrappers often pass a constant word table and a short array
    // of input pointers to another C function. Dynamic statics need guards.
    __device__ bool local(unsigned globals, const Symbol& fn, bool& returned) {
        bool storage = take(TK_STATIC);
        if (storage && kind() != TK_CONST) return false;
        Scalar t;
        if (!type(t) || t.kind == Kind::Void || !add(Value, t)) return false;
        if (!storage && take(TK_ASSIGN)) {
            if (count == globals+5 && pos+2 < ts.total_tokens && kind() == TK_IDENT &&
                ts.d_kind[pos+1] == TK_LBRACK && ts.d_kind[pos+2] != TK_INT) {
                returned = extract_words(fn, symbols+globals);
                return returned;
            }
            return expression(NeedValue, t, false, !t.is_const);
        }
        if (t.kind == Kind::NullPtr || !take(TK_LBRACK) || !integer()) return false;
        uint64_t size = ts.d_val[pos-1];
        if (!size || !take(TK_RBRACK) || !take(TK_ASSIGN) || !take(TK_LBRACE)) return false;
        while (kind() != TK_RBRACE) {
            if (!size) return false;
            --size;
            if (!integer()) {
                Symbol* s = lookup();
                if (storage || !s || s->role != Value || s->type.by_value()) return false;
                ++pos;
            }
            if (!take(TK_COMMA)) break;
        }
        return take(TK_RBRACE) && take(TK_SEMI);
    }

    __device__ bool tag() {
        if (kind() != TK_IDENT || reserved() || pos+1 >= ts.total_tokens) return false;
        for (unsigned i = 0; i < tag_count; ++i) {
            uint32_t prev = tag_names[i];
            if (!same(prev, pos)) continue;
            if (ts.d_kind[prev-1] != ts.d_kind[pos-1]) return false;
            last_tag = i + 1;
            if (ts.d_kind[pos+1] == TK_LBRACE) {
                if (ts.d_kind[prev+1] == TK_LBRACE) return false;
                tag_names[i] = pos;
            }
            ++pos;
            return true;
        }
        Symbol* existing = lookup_in(0);
        if ((existing && (existing->role == ScopedEnum || existing->role == LayoutClass)) ||
            tag_count == 64) return false;
        tag_names[tag_count++] = pos++;
        last_tag = tag_count;
        return true;
    }

    // A scoped enum with a fixed underlying type is complete even at
    // its opaque declaration. Keep the scoped identity separate from the
    // storage typedef. Only layout contexts may use it as a type.
    __device__ bool scoped_enum() {
        uint32_t start = pos - 1;
        ++pos; // class or struct
        uint32_t name = pos;
        if (kind() != TK_IDENT) return false;
        Symbol* sym = lookup_in(scope_id);
        if (sym) {
            if (sym->role != ScopedEnum) return false;
            use_name(pos++, sym->name);
        } else {
            if (!scope_id) {
                for (unsigned i = 0; i < tag_count; ++i)
                    if (same(name, tag_names[i])) return false;
            }
            if (!add(ScopedEnum)) return false;
            sym = &symbols[count-1];
            if (!alias_name(*sym)) return false;
            sym->type.kind = Kind::Named;
            sym->type.record = uint16_t(count);
        }
        Scalar base{};
        base.kind = Kind::Int;
        bool explicit_base = take(TK_COLON);
        if (explicit_base && (!type(base) || base.kind < Kind::Char || base.kind > Kind::ULongLong ||
                              base.is_const)) return false;
        if (sym->type.base != Kind::Invalid && sym->type.base != base.kind) return false;
        sym->type.base = base.kind;
        uint32_t end = pos;
        if (take(TK_LBRACE)) {
            if (sym->start || !take(TK_RBRACE)) return false;
            sym->start = end;
            ts.d_kind[end] = ts.d_kind[end+1] = TK_SEMI;
        }
        if (!take(TK_SEMI)) return false;
        // Move only the name past the checked base specifiers. The C
        // declaration pass sees the exact storage width and signedness.
        ts.d_kind[start] = TK_TYPEDEF;
        if (explicit_base) {
            ts.d_kind[start+1] = ts.d_kind[name+1] = TK_EXTENSION;
            reverse_header(name+1, end);
            reverse_header(name, end);
            if (sym->name == name) sym->name = end-1;
        } else ts.d_kind[start+1] = TK_INT_KW;
        return true;
    }

    // Validate the value used for duplicate switch labels without
    // replacing the original expression. Work in 64 bits and check each
    // intermediate before feeding it to another operation. Within an
    // unfinished enum, an earlier unsigned initializer can still affect
    // promotions. Accept only nonnegative arithmetic in that case.
    __device__ bool enum_initializer(uint32_t owner, int64_t& value, bool& uns) {
        struct Frame {
            int32_t sum, term, lhs;
            TokKind op, shift;
            bool subtract, negate;
        };
        Frame outer[8], f{};
        bool signed_only = false;
        uns = false;
        unsigned depth = 0;
        for (unsigned i = 0; i < 32; ++i) {
            bool negate;
            for (;;) {
                negate = take(TK_MINUS);
                if (negate) signed_only = true;
                else take(TK_PLUS);
                if (!take(TK_LPAREN)) break;
                if (depth == 8) return false;
                f.negate = negate;
                outer[depth++] = f;
                f = {};
            }
            if (kind() == TK_IDENT) {
                Enumerator item;
                if (!enumerator(pos, item)) return false;
                uns |= item.owner == owner && item.unsigned_value;
                value = item.value;
                ++pos;
            } else {
                if (!integer() || ts.d_len[pos-1] > 16 || ts.d_val[pos-1] > 0x80000000ull) return false;
                value = int64_t(ts.d_val[pos-1]);
                uns |= (ts.d_flags[pos-1] & TF_UNSIGNED) != 0;
                // Unsuffixed octal and hex 0x80000000 are unsigned.
                if (value == 0x80000000ll && ts.d_src[ts.d_off[pos-1]] == '0') return false;
            }
            for (;;) {
                if (negate) value = -value;
                if (value < INT32_MIN || value > INT32_MAX) return false;
                signed_only |= value < 0;
                if (f.op == TK_STAR) value *= f.term;
                else if (f.op == TK_SLASH || f.op == TK_PERCENT) {
                    if (!value || (f.term == INT32_MIN && value == -1)) return false;
                    value = f.op == TK_SLASH ? f.term / value : f.term % value;
                }
                if (value < INT32_MIN || value > INT32_MAX) return false;
                signed_only |= value < 0;
                f.op = kind();
                if (f.op == TK_STAR || f.op == TK_SLASH || f.op == TK_PERCENT) {
                    f.term = int32_t(value);
                    ++pos;
                    break;
                }
                value = f.subtract ? f.sum - value : f.sum + value;
                if (value < INT32_MIN || value > INT32_MAX) return false;
                signed_only |= value < 0;
                if (uns && signed_only) return false;
                if (take(TK_PLUS) || take(TK_MINUS)) {
                    f.subtract = f.op == TK_MINUS;
                    f.sum = int32_t(value);
                    break;
                }
                // Shifts have lower precedence than addition. Finish
                // the entire right-hand sum before applying a pending
                // shift. A following shift consumes this result as lhs.
                if (f.shift == TK_SHL || f.shift == TK_SHR) {
                    if (value < 0 || value >= 32) return false;
                    value = f.shift == TK_SHL ? int64_t(f.lhs) << value : f.lhs >> value;
                    if (value > INT32_MAX) return false;
                }
                if (f.op == TK_SHL || f.op == TK_SHR) {
                    // Avoid implementation-defined signed right shifts
                    // and undefined left shifts of negative operands.
                    if (value < 0) return false;
                    TokKind op = f.op;
                    f = {};
                    f.shift = op;
                    f.lhs = int32_t(value);
                    ++pos;
                    break;
                }
                if (!depth) return kind() == TK_COMMA || kind() == TK_RBRACE;
                if (!take(TK_RPAREN)) return false;
                f = outer[--depth];
                negate = f.negate;
            }
        }
        return false;
    }

    // Unscoped enums with 32-bit values. Keep the original declaration
    // and all initializer references intact for the C declaration pass.
    __device__ bool enumeration(bool alias) {
        const uint32_t owner = pos - 1;
        Symbol* named = nullptr;
        if (kind() == TK_IDENT) {
            if (!tag()) return false;
            --pos;
            if (!add(EnumType)) return false;
            named = &symbols[count-1];
            named->start = owner;
        }
        if (!take(TK_LBRACE) || kind() == TK_RBRACE) return false;
        if (!enum_heads) {
            if (next_name >= ts.src_cap || ts.src_cap - next_name < enum_heads_bytes) return false;
            enum_heads = next_name;
            memset(ts.d_src + enum_heads, 0, enum_heads_bytes);
            next_name += enum_heads_bytes;
        }
        int64_t value = 0;
        bool uns = false;
        do {
            Enumerator entry;
            if (kind() != TK_IDENT || lookup_in(0) || reserved() || enumerator(pos, entry) ||
                enum_count == max_enumerators || next_name >= ts.src_cap ||
                ts.src_cap - next_name < sizeof(entry)) return false;
            const uint32_t name = pos++;
            if (take(TK_ASSIGN) && !enum_initializer(owner, value, uns)) return false;
            if (value > 0x7fffffff) return false;
            entry.name = name;
            entry.owner = owner;
            entry.unsigned_value = uns;
            entry.value = int32_t(value++);
            char* bucket = ts.d_src + enum_bucket(name);
            memcpy(&entry.previous, bucket, sizeof(entry.previous));
            memcpy(ts.d_src + next_name, &entry, sizeof(entry));
            memcpy(bucket, &next_name, sizeof(next_name));
            next_name += sizeof(entry);
            ++enum_count;
        } while (take(TK_COMMA) && kind() != TK_RBRACE);
        if (!take(TK_RBRACE)) return false;
        if (alias) {
            if (named && named == lookup_in(0)) named->label = pos++;
            else {
                if (!add(EnumType)) return false;
                symbols[count-1].start = owner;
                symbols[count-1].label = pos - 1;
            }
        }
        return take(TK_SEMI);
    }

    __device__ bool enum_type(Scalar& t) {
        if (!take(TK_ENUM)) return false;
        Symbol* tag = lookup_in(0);
        if (!tag || tag->role != EnumType || tag->name != tag->start + 1) return false;
        t = {};
        t.kind = Kind::Named;
        t.record = uint16_t(tag - symbols + 1);
        ++pos;
        return true;
    }

    // Non-type enum parameter selecting between two unary calls. Both
    // names are nondependent, so resolve and check both at definition
    // time, even when no specialization is ever requested.
    __device__ bool enum_dispatch_template(uint32_t start) {
        Symbol* tag = lookup_in(0);
        if (!tag || tag->role != EnumType || !take(TK_IDENT)) return false;
        uint32_t parameter = pos;
        Enumerator item;
        Scalar result;
        if (kind() != TK_IDENT || lookup() || reserved() || enumerator(pos, item) ||
            !take(TK_IDENT) || !take(TK_GT) || !take(TK_INLINE) || !type(result) ||
            !word_bits(result.kind) || result.is_const || result.volatile_base ||
            spelling("main") || trait_name(parameter) || !add(EnumDispatch, result)) return false;
        Symbol& fn = symbols[count-1];
        fn.start = tag->start;
        unsigned globals = count;
        if (!take(TK_LPAREN) || !type(fn.first) || !word_bits(fn.first.kind) ||
            fn.first.is_const || fn.first.volatile_base || trait_name(parameter) ||
            !add(Value, fn.first) || !take(TK_RPAREN) || !take(TK_LBRACE) ||
            !take(TK_IF) || !take(TK_LPAREN) || !trait_name(parameter) || !take(TK_IDENT))
            return false;
        bool eq = take(TK_EQ);
        if ((!eq && !take(TK_NE)) || !enumerator(pos, item) || item.owner != fn.start ||
            !take(TK_IDENT) || !take(TK_RPAREN)) return false;
        fn.label = uint32_t(item.value);
        for (unsigned i = 0; i < 2; ++i) {
            if (i && !take(TK_ELSE)) return false;
            if (!take(TK_RETURN)) return false;
            Symbol* callee = lookup_in(0);
            if (!callee || callee->role != Definition || callee->prototype_only ||
                callee->arity != 1 || callee->variadic || callee->alternate || callee->label ||
                callee->inline_callee[0] || callee->inline_callee[1] ||
                !callee->type.same_as(result) || !same_parameter(callee->first, fn.first) ||
                !mark_called(*callee, pos) || !take(TK_IDENT) || !take(TK_LPAREN) ||
                lookup() != symbols+globals || !take(TK_IDENT) || !take(TK_RPAREN) ||
                !take(TK_SEMI)) return false;
            fn.inline_callee[i ? !eq : eq] = uint32_t(callee - symbols + 1);
        }
        if (!take(TK_RBRACE)) return false;
        pop_symbols(globals);
        // No addressable specialization is needed for direct calls.
        for (uint32_t i = start; i < pos; ++i) {
            ts.d_kind[i] = TK_SEMI;
            ts.d_flags[i] = 0;
        }
        return true;
    }

    __device__ bool enum_dispatch_call(const Symbol& fn, uint32_t name, Kind result) {
        Enumerator arg;
        if (result != fn.type.kind || !take(TK_LT) || lookup() || !enumerator(pos, arg) ||
            arg.owner != fn.start || !take(TK_IDENT) || !take(TK_GT)) return false;
        uint32_t close = pos-1;
        if (!take(TK_LPAREN) || kind() != TK_IDENT || word_operand() != fn.first.kind ||
            !take(TK_RPAREN) || !take(TK_SEMI)) return false;
        // Compare values rather than names so synonymous enumerators
        // instantiate the same arm. Preserve the callee's ABI spelling.
        const Symbol& callee = symbols[fn.inline_callee[uint32_t(arg.value) == fn.label]-1];
        for (uint32_t i = name; i < close; ++i) ts.d_kind[i] = TK_EXTENSION;
        ts.d_kind[close] = TK_IDENT;
        use_name(close, callee.name);
        if (!callee.cxx) {
            uint32_t end = pos;
            pos = close;
            if (lookup() != &callee) return false;
            pos = end;
        }
        return true;
    }

    // One-parameter type traits mapping selected integral types to the
    // same nested scoped-enum alias. A single entry holds the specialization
    // set (start), member name token (label) and cv forwarding rules
    // (alternate). The alias template refers to its primary by index.
    __device__ bool trait_name(uint32_t token) const {
        return kind() == TK_IDENT && dev_streq(ts.d_src + ts.d_off[token], ts.d_len[token],
                                               ts.d_src + ts.d_off[pos], ts.d_len[pos]);
    }

    __device__ unsigned trait_argument(const Scalar& t) const {
        static_assert(unsigned(Kind::Char32) < 32, "trait argument mask overflow");
        if ((t.kind >= Kind::Bool && t.kind <= Kind::ULongLong) ||
            (t.kind >= Kind::WChar && t.kind <= Kind::Char32)) return 1u << unsigned(t.kind);
        return 0;
    }

    __device__ bool trait_specialization(Symbol& trait) {
        Scalar arg;
        if (!type(arg) || arg.is_const || !take(TK_GT) || !take(TK_LBRACE) ||
            !spelling("using") || !take(TK_IDENT)) return false;
        unsigned bit = trait_argument(arg);
        if (!bit || (trait.start & bit) || kind() != TK_IDENT || reserved() ||
            lookup_in(scope_id) == &trait || (trait.label && !trait_name(trait.label))) return false;
        uint32_t member = pos++;
        if (!take(TK_ASSIGN) || trait_name(member)) return false;
        Symbol* result = resolve();
        if (!result || result->role != ScopedEnum || !take(TK_IDENT) ||
            !take(TK_SEMI) || !take(TK_RBRACE)) return false;
        if (trait.label && !trait.type.same_as(result->type)) return false;
        trait.label = member;
        trait.type = result->type;
        trait.start |= bit;
        return true;
    }

    // Match only public inheritance from this same trait applied to the
    // unqualified parameter. An empty derived body cannot hide the member.
    __device__ bool trait_forwarder(Symbol& trait, uint32_t param) {
        unsigned cv = take(TK_CONST) ? 1 : 0;
        if (take(TK_VOLATILE)) {
            cv |= 2;
            if (cv == 2 && take(TK_CONST)) cv |= 1;
        }
        if (!cv || (trait.alternate & (1u << cv)) || !trait_name(param) ||
            !take(TK_IDENT) || !take(TK_GT) || !take(TK_COLON) ||
            lookup_in(scope_id) != &trait || !take(TK_IDENT) || !take(TK_LT) ||
            !trait_name(param) || !take(TK_IDENT) || !take(TK_GT) ||
            !take(TK_LBRACE) || !take(TK_RBRACE)) return false;
        trait.alternate |= 1u << cv;
        return true;
    }

    // Register only fully checked, always-inline constexpr operations.
    // Value forms convert each enum operand to unsigned and the result
    // back to the underlying type. Reference forms must assign the
    // corresponding value operation to their first parameter and return it.
    __device__ bool attributed_enum_function(uint32_t param) {
        if (!take(TK_LBRACK) || !take(TK_LBRACK)) return false;
        bool nodiscard = spelling("nodiscard");
        if (nodiscard && (!param || !take(TK_IDENT) || !take(TK_COMMA))) return false;
        if (!spelling("__gnu__") || !take(TK_IDENT) || !take(TK_COLON) || !take(TK_COLON) ||
            ts.d_off[pos-2]+1 != ts.d_off[pos-1] || !spelling("__always_inline__") ||
            !take(TK_IDENT) || !take(TK_RBRACK) || !take(TK_RBRACK) ||
            !spelling("constexpr") || !take(TK_IDENT)) return false;
        if (nodiscard) return conversion_template(param);
        Symbol* owner = lookup_in(scope_id);
        if (!owner || (param && trait_name(param)) || !take(TK_IDENT)) return false;
        uint32_t trait = 0;
        if (param) {
            if (owner->role != TraitAlias || !take(TK_LT) || !trait_name(param) ||
                !take(TK_IDENT) || !take(TK_GT)) return false;
            trait = owner->start + 1;
            owner = &symbols[symbols[trait-1].type.record-1];
        }
        bool update = take(TK_AMP);
        if (owner->role != ScopedEnum || owner->scope_id != scope_id ||
            !spelling("operator") || !take(TK_IDENT)) return false;
        TokKind op = update ? updated_operator(kind()) : kind();
        unsigned bit = enum_operator_bit(op);
        bool shift = op == TK_SHL || op == TK_SHR;
        if (!bit || shift != bool(param)) return false;
        if (update) {
            if (!(owner->alternate & bit) ||
                (shift && owner->inline_callee[op == TK_SHR] != trait)) return false;
            bit <<= 8;
        }
        ++pos;
        Kind base = owner->type.base;
        if ((base != Kind::UChar && base != Kind::UShort) || (owner->alternate & bit) ||
            !take(TK_LPAREN) || (param && trait_name(param)) || lookup_in(scope_id) != owner ||
            !take(TK_IDENT) || (update && !take(TK_AMP))) return false;
        uint32_t lhs = pos, rhs = 0;
        if (kind() != TK_IDENT || reserved() || lookup() || (param && trait_name(param)) ||
            !take(TK_IDENT)) return false;
        if (op != TK_TILDE) {
            if (!take(TK_COMMA) || (shift ? !trait_name(param) : lookup_in(scope_id) != owner) ||
                !take(TK_IDENT)) return false;
            rhs = pos;
            if (kind() != TK_IDENT || reserved() || lookup() || (param && trait_name(param)) ||
                trait_name(lhs) || !take(TK_IDENT)) return false;
        }
        if (!take(TK_RPAREN) || !spelling("noexcept") || !take(TK_IDENT) ||
            !take(TK_LBRACE) || !take(TK_RETURN)) return false;
        if (update) {
            if (!trait_name(lhs) || !take(TK_IDENT) || !take(TK_ASSIGN) ||
                !trait_name(lhs) || !take(TK_IDENT) || !take(op) ||
                !trait_name(rhs) || !take(TK_IDENT)) return false;
        } else {
            if (!take(TK_LPAREN) || lookup_in(scope_id) != owner || !take(TK_IDENT) ||
                !take(TK_RPAREN) || !take(TK_LPAREN) || !take(TK_UNSIGNED) ||
                !take(base == Kind::UChar ? TK_CHAR_KW : TK_SHORT) || !take(TK_RPAREN) ||
                !take(op == TK_TILDE ? TK_TILDE : TK_LPAREN)) return false;
            if (shift) {
                owner->label = pos; // original (unsigned) spans for compound shifts
                owner->inline_callee[op == TK_SHR] = trait;
            }
            if (!take(TK_LPAREN) || !take(TK_UNSIGNED) || !take(TK_RPAREN) ||
                !trait_name(lhs) || !take(TK_IDENT)) return false;
            if (rhs) {
                if (!take(op)) return false;
                if (!shift && (!take(TK_LPAREN) || !take(TK_UNSIGNED) || !take(TK_RPAREN))) return false;
                if (!trait_name(rhs) || !take(TK_IDENT) || !take(TK_RPAREN)) return false;
            }
        }
        if (!take(TK_SEMI) || !take(TK_RBRACE)) return false;
        owner->alternate |= bit;
        return true;
    }

    // The parameter alias is a non-deduced context. Bind only explicit
    // template arguments, with the same T in the return type and cast.
    __device__ bool conversion_template(uint32_t param) {
        if (!trait_name(param) || !take(TK_IDENT) || trait_name(param) ||
            !add(EnumConversion) || !take(TK_LPAREN) || trait_name(param)) return false;
        Symbol& fn = symbols[count-1];
        Symbol* alias = lookup_in(scope_id);
        if (!alias || alias->role != TraitAlias || !take(TK_IDENT) || !take(TK_LT) ||
            !trait_name(param) || !take(TK_IDENT) || !take(TK_GT)) return false;
        uint32_t arg = pos;
        if (kind() != TK_IDENT || reserved() || trait_name(param) || lookup() ||
            !take(TK_IDENT) || !take(TK_RPAREN) || !spelling("noexcept") || !take(TK_IDENT) ||
            !take(TK_LBRACE) || !take(TK_RETURN) || !trait_name(param) ||
            !take(TK_IDENT) || !take(TK_LPAREN) || !trait_name(arg) || !take(TK_IDENT) ||
            !take(TK_RPAREN) || !take(TK_SEMI) || !take(TK_RBRACE)) return false;
        fn.start = alias->start;
        fn.must_use = true;
        return true;
    }

    // A value class with a signed offset and a dependent state field.
    // Store the offset type token, both field names, the accessor name and
    // a set of independently checked operations. No name has special meaning.
    enum OffsetOp : unsigned {
        InvalidOffset=0,
        DefaultCtor=1, OffsetCtor=2, CopyCtor=4, CopyAssign=8, Destructor=16,
        ConvertOffset=32, SetState=64, GetState=128, Increment=256, Decrement=512,
        PlusOffset=1024, MinusOffset=2048, Difference=4096, Equal=8192, Unequal=16384
    };

    __device__ bool identifier(const char* word) {
        return spelling(word) && take(TK_IDENT);
    }
    __device__ bool named(uint32_t token) {
        return trait_name(token) && take(TK_IDENT);
    }
    __device__ bool empty_args() {
        return take(TK_LPAREN) && take(TK_RPAREN);
    }
    __device__ bool default_method() {
        return take(TK_ASSIGN) && take(TK_DEFAULT) && take(TK_SEMI);
    }
    __device__ bool offset_name(const Symbol& cls, uint32_t param) {
        if (kind() != TK_IDENT || reserved() || trait_name(cls.name) || trait_name(param) ||
            trait_name(cls.start) || (cls.inline_callee[0] && trait_name(cls.inline_callee[0])) ||
            (cls.inline_callee[1] && trait_name(cls.inline_callee[1]))) return false;
        ++pos;
        return true;
    }
    __device__ bool copy_arg(const Symbol& cls) {
        return take(TK_LPAREN) && take(TK_CONST) && named(cls.name) &&
               take(TK_AMP) && take(TK_RPAREN);
    }
    __device__ bool offset_parameter(const Symbol& cls, uint32_t param, uint32_t& arg) {
        if (!take(TK_LPAREN) || !named(cls.start)) return false;
        arg = pos;
        return offset_name(cls, param) && take(TK_RPAREN);
    }

    __device__ unsigned offset_member(Symbol& cls, uint32_t param) {
        const uint32_t off = cls.inline_callee[0], state = cls.inline_callee[1];
        if (take(TK_TILDE))
            return named(cls.name) && empty_args() && default_method() ? Destructor : InvalidOffset;
        if (identifier("operator")) {
            return named(cls.start) && empty_args() && take(TK_CONST) && take(TK_LBRACE) &&
                   take(TK_RETURN) && named(off) && take(TK_SEMI) && take(TK_RBRACE) ? ConvertOffset : InvalidOffset;
        }
        if (kind() == TK_VOID || trait_name(param)) {
            bool setter = take(TK_VOID);
            if (!setter && !named(param)) return 0;
            uint32_t member = pos;
            if ((cls.label && !trait_name(cls.label)) || !offset_name(cls, param)) return 0;
            cls.label = member;
            if (!setter)
                return empty_args() && take(TK_CONST) && take(TK_LBRACE) && take(TK_RETURN) &&
                       named(state) && take(TK_SEMI) && take(TK_RBRACE) ? GetState : InvalidOffset;
            if (!take(TK_LPAREN) || !named(param)) return 0;
            uint32_t arg = pos;
            return offset_name(cls, param) && take(TK_RPAREN) && take(TK_LBRACE) &&
                   named(state) && take(TK_ASSIGN) && named(arg) && take(TK_SEMI) &&
                   take(TK_RBRACE) ? SetState : InvalidOffset;
        }
        if (named(cls.start)) {
            if (!identifier("operator") || !take(TK_MINUS) || !take(TK_LPAREN) ||
                !take(TK_CONST) || !named(cls.name) || !take(TK_AMP)) return 0;
            uint32_t arg = pos;
            return offset_name(cls, param) && take(TK_RPAREN) && take(TK_CONST) &&
                   take(TK_LBRACE) && take(TK_RETURN) && named(off) && take(TK_MINUS) &&
                   named(arg) && take(TK_DOT) && named(off) && take(TK_SEMI) &&
                   take(TK_RBRACE) ? Difference : InvalidOffset;
        }
        if (!named(cls.name)) return 0;
        if (kind() == TK_LPAREN) {
            if (pos+1 >= ts.total_tokens) return 0;
            if (ts.d_kind[pos+1] == TK_CONST)
                return copy_arg(cls) && default_method() ? CopyCtor : InvalidOffset;
            uint32_t arg = 0;
            if (ts.d_kind[pos+1] == TK_RPAREN) {
                if (!empty_args()) return 0;
            } else if (!offset_parameter(cls, param, arg)) return 0;
            if (!take(TK_COLON) || !named(off) || !take(TK_LPAREN) ||
                !(arg ? named(arg) : (spelling("0") && take(TK_INT))) ||
                !take(TK_RPAREN) || !take(TK_COMMA) || !named(state) || !empty_args() ||
                !take(TK_LBRACE) || !take(TK_RBRACE)) return 0;
            return arg ? OffsetCtor : DefaultCtor;
        }
        bool update = take(TK_AMP);
        if (!identifier("operator")) return 0;
        if (update && take(TK_ASSIGN))
            return copy_arg(cls) && default_method() ? CopyAssign : InvalidOffset;
        bool plus = take(update ? TK_ADD_ASSIGN : TK_PLUS);
        if (!plus && !take(update ? TK_SUB_ASSIGN : TK_MINUS)) return 0;
        uint32_t arg;
        if (!offset_parameter(cls, param, arg) || (!update && !take(TK_CONST)) || !take(TK_LBRACE))
            return 0;
        TokKind operation = plus ? TK_ADD_ASSIGN : TK_SUB_ASSIGN;
        if (update) {
            if (!named(off) || !take(operation) || !named(arg) || !take(TK_SEMI) ||
                !take(TK_RETURN) || !take(TK_STAR) || !identifier("this") ||
                !take(TK_SEMI) || !take(TK_RBRACE)) return 0;
            return plus ? Increment : Decrement;
        }
        // Copy first, then apply the matching verified update to the copy.
        if (!named(cls.name)) return 0;
        uint32_t local = pos;
        if (trait_name(arg) || !offset_name(cls, param) || !take(TK_LPAREN) || !take(TK_STAR) ||
            !identifier("this") || !take(TK_RPAREN) || !take(TK_SEMI) || !named(local) ||
            !take(operation) || !named(arg) || !take(TK_SEMI) || !take(TK_RETURN) ||
            !named(local) || !take(TK_SEMI) || !take(TK_RBRACE)) return 0;
        return plus ? PlusOffset : MinusOffset;
    }

    __device__ bool offset_class(uint32_t param) {
        if (trait_name(param) || !add(OffsetClass) || !take(TK_LBRACE)) return false;
        Symbol& cls = symbols[count-1];
        if (identifier("private") && !take(TK_COLON)) return false;
        Symbol* offset = lookup();
        if (!offset || offset->role != Alias || trait_name(param) || offset->type.is_const ||
            offset->type.volatile_base || (offset->type.kind != Kind::Int &&
            offset->type.kind != Kind::Long && offset->type.kind != Kind::LongLong)) return false;
        cls.first = offset->type;
        cls.start = pos++;
        cls.trailing[0].record = uint16_t(offset - symbols + 1);
        for (unsigned i = 0; i < 2; ++i) {
            if (i && !named(param)) return false;
            uint32_t field = pos;
            if (!offset_name(cls, param) || !take(TK_SEMI)) return false;
            cls.inline_callee[i] = field;
        }
        if (!identifier("public") || !take(TK_COLON)) return false;
        while (!take(TK_RBRACE)) {
            unsigned bit = offset_member(cls, param);
            if (!bit || (cls.alternate & bit)) return false;
            cls.alternate |= bit;
        }
        return (cls.alternate & (DefaultCtor | OffsetCtor)) &&
               (!(cls.alternate & PlusOffset) || (cls.alternate & Increment)) &&
               (!(cls.alternate & MinusOffset) || (cls.alternate & Decrement));
    }

    __device__ bool offset_comparison(uint32_t param) {
        if (!take(TK_INLINE) || (!take(TK_BOOL) && !identifier("bool")) ||
            !identifier("operator")) return false;
        TokKind op = kind();
        if ((op != TK_EQ && op != TK_NE) || !take(op) || !take(TK_LPAREN)) return false;
        Symbol* cls = nullptr;
        uint32_t args[2];
        for (unsigned i = 0; i < 2; ++i) {
            if ((i && !take(TK_COMMA)) || !take(TK_CONST) || trait_name(param)) return false;
            Symbol* found = lookup_in(scope_id);
            if (!found || found->role != OffsetClass || (i && found != cls) ||
                !take(TK_IDENT) || !take(TK_LT) || !named(param) ||
                !take(TK_GT) || !take(TK_AMP)) return false;
            cls = found;
            args[i] = pos;
            if ((i && trait_name(args[0])) || !offset_name(*cls, param)) return false;
        }
        unsigned bit = op == TK_EQ ? Equal : Unequal;
        if (!(cls->alternate & ConvertOffset) || (cls->alternate & bit) ||
            !take(TK_RPAREN) || !take(TK_LBRACE) || !take(TK_RETURN)) return false;
        for (unsigned i = 0; i < 2; ++i) {
            if ((i && !take(op)) || trait_name(param) ||
                lookup() != &symbols[cls->trailing[0].record-1] || !named(cls->start) ||
                !take(TK_LPAREN) || !named(args[i]) || !take(TK_RPAREN)) return false;
        }
        if (!take(TK_SEMI) || !take(TK_RBRACE)) return false;
        cls->alternate |= bit;
        return true;
    }

    // A nonvirtual class with unused inline methods needs its data layout
    // but no emitted functions. Check every definition in class scope. No
    // object or member access is permitted for this type outside the class.
    __device__ bool class_binding(Role role, Scalar type = {}) {
        // A later member can hide a global used by an earlier method.
        // Reject shadowing instead of resolving those calls prematurely.
        Enumerator item;
        return kind() == TK_IDENT && !lookup_in(0) && !enumerator(pos, item) && add(role, type);
    }

    // Fields and named parameters share the same small set of types.
    __device__ bool class_variable() {
        Scalar t{};
        if (take(TK_INT_KW)) t.kind = Kind::Int;
        else if (take(TK_VOID)) {
            t.kind = Kind::Void;
            if (take(TK_LPAREN))
                return take(TK_STAR) && class_binding(Callback, t) && take(TK_RPAREN) &&
                       take(TK_LPAREN) && take(TK_VOID) && take(TK_STAR) && take(TK_RPAREN);
            if (!take(TK_STAR) || !t.pointer_to()) return false;
        } else return false;
        return class_binding(Value, t);
    }

    __device__ bool class_argument(Scalar expected, bool read_only) {
        // A void result represents the void (*)(void *) callback declarator.
        bool callback = expected.kind == Kind::Void;
        if (kind() == TK_INT)
            return integer() && ts.d_len[pos-1] <= 16 &&
                   ts.d_val[pos-1] <= (expected.kind == Kind::Int ? 0x7fffffffu : 0u);
        bool address = take(TK_AMP);
        Symbol* arg = lookup_in(scope_id);
        if (!arg) {
            Enumerator item;
            return !address && expected.kind == Kind::Int && kind() == TK_IDENT &&
                   enumerator(pos, item) && take(TK_IDENT);
        }
        if (arg->role != (callback ? Callback : Value)) return false;
        Scalar actual = arg->type;
        if (address && (callback || read_only || !actual.pointer_to())) return false;
        return actual.same_as(expected) && take(TK_IDENT);
    }

    __device__ bool class_statement(bool read_only) {
        if (take(TK_IF)) {
            Scalar condition{};
            condition.kind = Kind::Int;
            if (!take(TK_LPAREN) || !class_argument(condition, read_only) || !take(TK_RPAREN)) return false;
        }
        Symbol* target = lookup();
        if (!target || !take(TK_IDENT)) return false;
        if (target->scope_id == scope_id) {
            if (take(TK_ASSIGN))
                return !read_only && (target->role == Value || target->role == Callback) &&
                       class_argument(target->type, false) && take(TK_SEMI);
            Scalar context{};
            context.kind = Kind::Void;
            return target->role == Callback && context.pointer_to() && take(TK_LPAREN) &&
                   class_argument(context, read_only) && take(TK_RPAREN) && take(TK_SEMI);
        }
        if (target->role != Function || target->cxx || target->internal || target->prototype_only ||
            target->variadic || target->callback_parameter || target->array_parameter || target->arity > 3 ||
            target->must_use || target->deprecated || target->no_return ||
            (target->type.kind != Kind::Int && target->type.kind != Kind::Void) || !take(TK_LPAREN)) return false;
        for (unsigned i = 0; i < target->arity; ++i) {
            Scalar arg = i ? target->trailing[i-1] : target->first;
            if ((arg.kind != Kind::Int && !(arg.pointers == 1 && (arg.base == Kind::Int || arg.base == Kind::Void))) ||
                (i && !take(TK_COMMA)) || !class_argument(arg, read_only)) return false;
        }
        return take(TK_RPAREN) && take(TK_SEMI);
    }

    __device__ bool class_method(Symbol& cls, unsigned fields_end) {
        bool destructor = take(TK_TILDE);
        bool ctor = !destructor && trait_name(cls.name);
        if (ctor || destructor) {
            unsigned bit = ctor ? 1 : 2;
            if ((cls.start & bit) || !named(cls.name)) return false;
            cls.start |= bit;
        } else if (!take(TK_VOID) || !class_binding(Definition)) return false;
        unsigned params = count;
        if (!take(TK_LPAREN)) return false;
        if (!destructor && kind() != TK_RPAREN) {
            do {
                if (count-params == max_params || !class_variable()) return false;
            } while (take(TK_COMMA));
        }
        if (!take(TK_RPAREN)) return false;
        bool read_only = !ctor && !destructor && take(TK_CONST);
        if (ctor && take(TK_COLON)) {
            do {
                Symbol* field = lookup_in(scope_id);
                if (!field || field >= symbols+fields_end || field->called || !take(TK_IDENT) ||
                    !take(TK_LPAREN) || !class_argument(field->type, false) || !take(TK_RPAREN)) return false;
                field->called = true; // One initializer per field in the single constructor.
            } while (take(TK_COMMA));
        }
        if (!take(TK_LBRACE)) return false;
        while (!take(TK_RBRACE))
            if (!class_statement(read_only)) return false;
        pop_symbols(params);
        return true;
    }

    __device__ bool layout_class() {
        uint32_t start = pos++;
        if (kind() != TK_IDENT) return false;
        for (unsigned i = 0; i < tag_count; ++i)
            if (same(pos, tag_names[i])) return false;
        if (!add(LayoutClass) || !take(TK_LBRACE)) return false;
        Symbol& cls = symbols[count-1];
        cls.type.record = scope_id = uint16_t(count);
        while (kind() == TK_INT_KW || kind() == TK_VOID)
            if (!class_variable() || !take(TK_SEMI)) return false;
        unsigned fields_end = count;
        uint32_t end = pos;
        if (fields_end == scope_id || !identifier("public") || !take(TK_COLON)) return false;
        while (!take(TK_RBRACE))
            if (!class_method(cls, fields_end)) return false;
        if (!take(TK_SEMI) || !record_text()) return false;
        pop_symbols(scope_id);
        scope_id = 0;
        // 'class Name { fields public: methods };' becomes a record
        // typedef. Keep all original field declarators for the layout pass.
        offset_token(end, TK_RBRACE, pos-2);
        offset_token(end+1, TK_IDENT, cls.name);
        cls.name = end+1;
        ts.d_kind[start] = TK_TYPEDEF;
        offset_punctuation(start+1, TK_STRUCT);
        for (uint32_t i = end+2; i < pos; ++i) {
            ts.d_kind[i] = TK_SEMI;
            ts.d_flags[i] = 0;
        }
        return true;
    }

    // An injected class name supports pointer layout before its definition.
    // Keep the declaring namespace distinct from an inline namespace whose
    // members are also found by lookup in the enclosing scope.
    __device__ bool incomplete_class(uint32_t owner = 0) {
        uint32_t start = pos++;
        if (Symbol* prior = lookup_in(scope_id)) {
            if (prior->role != IncompleteClass || prior->start != owner || !take(TK_IDENT))
                return false;
        } else {
            if (!add(IncompleteClass)) return false;
            symbols[count-1].start = owner;
        }
        if (!take(TK_SEMI)) return false;
        ts.d_kind[start] = ts.d_kind[start+1] = TK_SEMI;
        return true;
    }

    // Forward declarations introduce an incomplete class template. Keep
    // its arity and explicit specialization set distinct from a defined
    // trait. Neither a type layout nor a callable symbol exists yet.
    __device__ bool class_forward(unsigned arity, const uint32_t* params,
                                  const uint32_t* defaults, uint32_t owner) {
        for (unsigned i = 0; i < arity; ++i)
            if (params[i] && trait_name(params[i])) return false;
        Symbol* primary = lookup_in(scope_id);
        if (!primary) {
            if (!arity || !add(ClassTemplate)) return false;
            primary = &symbols[count-1];
            primary->arity = arity;
            primary->start = owner;
        } else if (primary->role != ClassTemplate || primary->start != owner || !take(TK_IDENT))
            return false;
        if (arity) {
            if (arity != primary->arity) return false;
            for (unsigned i = 1; i < arity; ++i) {
                if (!defaults[i-1]) continue;
                if (primary->inline_callee[i-1]) return false;
                primary->inline_callee[i-1] = defaults[i-1];
            }
            return true;
        }
        Scalar arg;
        if (primary->arity != 1 || !take(TK_LT) || !type(arg) || arg.is_const || !take(TK_GT))
            return false;
        unsigned bit = arg.kind == Kind::Void ? 1u << unsigned(Kind::Void) : trait_argument(arg);
        if (!bit) return false;
        primary->label |= bit;
        return true;
    }

    // A two-parameter constant class binds a type T and a value of that
    // type. Keep the static member (label), scalar and self aliases
    // (alternate and inline_callee[0]) and checked operators on the primary.
    enum ConstantOp : unsigned { ConvertConstant = 1, CallConstant = 2 };

    __device__ bool constant_role(Role role) const {
        return role == ConstantTemplate || role == ConstantAlias || role == ConstantType;
    }

    __device__ bool constant_class(uint32_t type_param, uint32_t value_param, bool is_class) {
        if (trait_name(type_param) || trait_name(value_param) || !add(ConstantTemplate) ||
            !take(TK_LBRACE)) return false;
        Symbol& cls = symbols[count-1];
        cls.start = count-1;
        if (is_class && (!identifier("public") || !take(TK_COLON))) return false;
        while (!take(TK_RBRACE)) {
            if (identifier("constexpr")) {
                bool convert = identifier("operator");
                unsigned op = convert ? ConvertConstant : CallConstant;
                if (!cls.label || (cls.inline_callee[1] & op) ||
                    (!named(type_param) && !(cls.alternate && named(cls.alternate))) ||
                    (!convert && (!identifier("operator") || !empty_args())) ||
                    !empty_args() || !take(TK_CONST)) return false;
                identifier("noexcept");
                if (!take(TK_LBRACE) || !take(TK_RETURN) || !named(cls.label) ||
                    !take(TK_SEMI) || !take(TK_RBRACE)) return false;
                cls.inline_callee[1] |= op;
                continue;
            }
            bool member = take(TK_STATIC);
            if (member) {
                if (cls.label || !identifier("constexpr") || !named(type_param)) return false;
            } else if (!identifier("using")) return false;
            uint32_t name = pos;
            if (kind() != TK_IDENT || reserved() || trait_name(type_param) || trait_name(value_param) ||
                trait_name(cls.name) || (cls.label && trait_name(cls.label)) ||
                (cls.alternate && trait_name(cls.alternate)) ||
                (cls.inline_callee[0] && trait_name(cls.inline_callee[0])) ||
                !take(TK_IDENT) || !take(TK_ASSIGN)) return false;
            if (member) {
                if (!named(value_param)) return false;
                cls.label = name;
            } else if (named(type_param)) {
                if (cls.alternate) return false;
                cls.alternate = name;
            } else {
                if (cls.inline_callee[0] || !named(cls.name) || !take(TK_LT) ||
                    !named(type_param) || !take(TK_COMMA) || !named(value_param) || !take(TK_GT))
                    return false;
                cls.inline_callee[0] = name;
            }
            if (!take(TK_SEMI)) return false;
        }
        return cls.label != 0;
    }

    __device__ Kind constant_kind() {
        if (identifier("bool")) return Kind::Bool;
        if (take(TK_INT_KW)) return Kind::Int;
        if (!take(TK_UNSIGNED)) return Kind::Invalid;
        take(TK_INT_KW);
        return Kind::UInt;
    }

    __device__ bool constant_literal(Kind k, uint32_t& value) {
        if (k == Kind::Bool) {
            value = spelling("true");
            return (value || spelling("false")) && take(TK_IDENT);
        }
        if (!word_literal(32) || (k == Kind::Int && ts.d_val[pos-1] > INT32_MAX)) return false;
        value = uint32_t(ts.d_val[pos-1]);
        return true;
    }

    // An alias template fixes T and forwards its own non-type parameter.
    // A concrete alias also binds the value. Neither needs C storage.
    __device__ bool constant_id(const Symbol& source, Kind& k, uint32_t& value, uint32_t param = 0) {
        if (!take(TK_IDENT)) return false;
        if (source.role == ConstantType) {
            k = source.type.kind;
            value = source.label;
            return !param;
        }
        if (!take(TK_LT)) return false;
        if (source.role == ConstantTemplate) {
            k = constant_kind();
            if (k == Kind::Invalid || !take(TK_COMMA)) return false;
        } else k = source.type.kind;
        return (param ? named(param) : constant_literal(k, value)) && take(TK_GT);
    }

    __device__ bool constant_alias(uint32_t start, Kind expected = Kind::Invalid) {
        uint32_t param = 0;
        if (expected != Kind::Invalid) {
            param = pos;
            if (kind() != TK_IDENT || reserved() || !take(TK_IDENT) || !take(TK_GT)) return false;
        }
        if (!identifier("using") || (param && trait_name(param))) return false;
        uint32_t name = pos;
        if (!take(TK_IDENT) || !take(TK_ASSIGN) || (param && trait_name(param))) return false;
        Symbol* source = resolve();
        Scalar t{};
        uint32_t value = 0;
        if (!source || !constant_role(source->role) || !constant_id(*source, t.kind, value, param) ||
            (param && expected != t.kind) || !take(TK_SEMI)) return false;
        uint32_t end = pos;
        pos = name;
        if (!add(param ? ConstantAlias : ConstantType, t)) return false;
        symbols[count-1].start = source->start;
        symbols[count-1].label = value;
        pos = end;
        for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_SEMI;
        return true;
    }

    // Only read the bound value. Address-taking and uses that require an
    // object representation or an out-of-line member remain unsupported.
    __device__ bool constant_read(const Symbol& source, Kind& k, uint32_t& value) {
        if (!constant_id(source, k, value)) return false;
        const Symbol& cls = symbols[source.start];
        if (take(TK_COLON))
            return take(TK_COLON) && ts.d_off[pos-2]+1 == ts.d_off[pos-1] && named(cls.label);
        if (!take(TK_LBRACE) || !take(TK_RBRACE)) return false;
        bool call = kind() == TK_LPAREN;
        return (cls.inline_callee[1] & (call ? CallConstant : ConvertConstant)) &&
               (!call || empty_args());
    }

    __device__ bool template_declaration(uint32_t owner = 0) {
        uint32_t start = pos++, params[3] = {}, defaults[2] = {};
        unsigned arity = 0;
        bool closed = false, dependent = false;
        if (!take(TK_LT)) return false;
        if (!scope_id) {
            Symbol* tag = lookup();
            if (tag && tag->role == EnumType) return enum_dispatch_template(start);
        }
        if (!owner) {
            Kind k = constant_kind();
            if (k != Kind::Invalid) return constant_alias(start, k);
        }
        if (!take(TK_GT)) {
            do {
                if (!owner && arity == 1 && params[0] && named(params[0])) {
                    if (kind() != TK_IDENT || reserved() || trait_name(params[0])) return false;
                    params[arity++] = pos++;
                    dependent = true;
                    break;
                }
                if (arity == 3 || (!spelling("typename") && !spelling("class")) || !take(TK_IDENT))
                    return false;
                if (kind() == TK_IDENT) {
                    if (reserved()) return false;
                    for (unsigned i = 0; i < arity; ++i)
                        if (params[i] && trait_name(params[i])) return false;
                    params[arity] = pos++;
                }
                // A trailing type parameter may default to a visible
                // unary class template applied to the first parameter.
                if (take(TK_ASSIGN)) {
                    if (!arity || !params[0]) return false;
                    for (unsigned i = 0; i <= arity; ++i)
                        if (params[i] && trait_name(params[i])) return false;
                    Symbol* base = lookup_in(scope_id);
                    if (!base || base->role != ClassTemplate || base->arity != 1 ||
                        !take(TK_IDENT) || !take(TK_LT) || !trait_name(params[0]) || !take(TK_IDENT))
                        return false;
                    defaults[arity-1] = uint32_t(base - symbols + 1);
                    closed = take(TK_SHR);
                    if (!closed && !take(TK_GT)) return false;
                } else if (arity == 2 && defaults[0]) return false;
                ++arity;
            } while (!closed && take(TK_COMMA));
            if (!closed && !take(TK_GT)) return false;
        }
        uint32_t param = params[0], old_wide = wide, old_narrow = narrow;
        bool is_struct = take(TK_STRUCT);
        bool is_class = !is_struct && spelling("class") && take(TK_IDENT);
        Symbol* prior = is_struct ? lookup_in(scope_id) : nullptr;
        bool forward = is_class || (is_struct && ((prior && prior->role == ClassTemplate) ||
                       (pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_SEMI)));
        bool function = !is_struct && !is_class && param && (kind() == TK_LBRACK || kind() == TK_INLINE);
        if (dependent) {
            if ((!is_struct && !is_class) || !constant_class(param, params[1], is_class)) return false;
        } else if (!scope_id) return false;
        else if (is_class && !owner && arity == 1 && param && pos+1 < ts.total_tokens &&
            ts.d_kind[pos+1] == TK_LBRACE) {
            if (!offset_class(param)) return false;
        } else if (forward) {
            if (!class_forward(arity, params, defaults, owner)) return false;
        } else if (owner || arity > 1 || (arity && !param)) return false;
        else if (function) {
            if (kind() == TK_INLINE ? !offset_comparison(param) : !attributed_enum_function(param)) return false;
        } else if (is_struct) {
            if (param && trait_name(param)) return false;
            Symbol* trait = lookup_in(scope_id);
            if (!trait) {
                if (!param || !add(TypeTrait) || !take(TK_LBRACE) || !take(TK_RBRACE)) return false;
            } else {
                if (trait->role != TypeTrait || trait->called || !take(TK_IDENT) || !take(TK_LT))
                    return false;
                if (param ? !trait_forwarder(*trait, param) : !trait_specialization(*trait)) return false;
            }
        } else {
            if (!param || !spelling("using") || !take(TK_IDENT) || trait_name(param) ||
                !add(TraitAlias) || !take(TK_ASSIGN) || !spelling("typename") ||
                !take(TK_IDENT) || trait_name(param)) return false;
            Symbol* trait = lookup_in(scope_id);
            if (!trait || trait->role != TypeTrait || !trait->label || !take(TK_IDENT) ||
                !take(TK_LT) || !trait_name(param) || !take(TK_IDENT) || !take(TK_GT) ||
                !take(TK_COLON) || !take(TK_COLON) || ts.d_off[pos-2]+1 != ts.d_off[pos-1] ||
                !trait_name(trait->label) || !take(TK_IDENT)) return false;
            symbols[count-1].start = uint32_t(trait - symbols);
        }
        if (!function && !take(TK_SEMI)) return false;
        // Template definitions require no separate emitted storage.
        // Character types here require no backend token expansion.
        wide = old_wide;
        narrow = old_narrow;
        for (uint32_t i = start; i < pos; ++i) {
            ts.d_kind[i] = TK_SEMI;
            ts.d_flags[i] = 0;
        }
        return true;
    }

    // Materialize each distinct specialization once. The C backend
    // computes the two-field record layout for the actual state type.
    __device__ bool offset_alias(Symbol& cls) {
        uint32_t start = pos-1, owner = uint32_t(&cls - symbols + 1);
        if (!take(TK_IDENT) || !take(TK_LT)) return false;
        uint32_t key = pos;
        Scalar state;
        if (!type(state, true) || pos != key+1 || state.is_const ||
            (ts.d_flags[key] & TF_WIDE) || !take(TK_GT)) return false;
        if (state.record) {
            if (state.pointers || symbols[state.record-1].role != Record) return false;
        } else if (!trait_argument(state)) return false;
        Symbol* prior = lookup_in(scope_id);
        if (prior) {
            if (prior->role != OffsetAlias || prior->start != owner || !prior->first.same_as(state) ||
                !take(TK_IDENT) || !take(TK_SEMI)) return false;
            for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_SEMI;
            return true;
        }
        if (!add(OffsetAlias) || !take(TK_SEMI)) return false;
        Symbol& alias = symbols[count-1];
        if (!alias_name(alias)) return false;
        alias.start = owner;
        alias.first = state;
        for (unsigned i = 0; i+1 < count; ++i) {
            const Symbol& original = symbols[i];
            if (original.role != OffsetAlias || original.start != owner || !original.first.same_as(state))
                continue;
            alias.label = original.label;
            use_name(start+1, original.name);
            for (unsigned j = 2; j < 5; ++j) ts.d_kind[start+j] = TK_EXTENSION;
            return true;
        }
        alias.label = count;
        if (!record_text()) return false;
        ts.d_flags[pos-1] = offset_record_marker << 8;
        ts.d_val[pos-1] = owner;
        ++offset_records;
        return true;
    }

    // Bind one explicit argument, requiring defaults for every other
    // parameter. The primary and canonical argument identify the incomplete
    // type since a default can never change after its declaration.
    __device__ bool class_alias(Symbol& primary) {
        uint32_t start = pos-1, old_wide = wide, old_narrow = narrow;
        for (unsigned i = 1; i < primary.arity; ++i)
            if (!primary.inline_callee[i-1]) return false;
        Scalar arg;
        if (!take(TK_IDENT) || !take(TK_LT) || !type(arg) || arg.is_const ||
            (!trait_argument(arg) && arg.kind != Kind::Void) || !take(TK_GT)) return false;
        uint32_t id = uint32_t(&primary - symbols + 1);
        if (Symbol* prior = lookup_in(scope_id)) {
            if (prior->role != ClassAlias || prior->start != id ||
                prior->label != unsigned(arg.kind) || !take(TK_IDENT)) return false;
        } else {
            if (!add(ClassAlias)) return false;
            symbols[count-1].start = id;
            symbols[count-1].label = unsigned(arg.kind);
        }
        if (!take(TK_SEMI)) return false;
        wide = old_wide;
        narrow = old_narrow;
        for (uint32_t i = start; i < pos; ++i) {
            ts.d_kind[i] = TK_SEMI;
            ts.d_flags[i] = 0;
        }
        return true;
    }

    __device__ bool offset_input(Scalar expected) {
        Symbol* value = lookup();
        return value && value->role == Value && value->type.same_as(expected) &&
               ts.d_kind[value->name+1] != TK_LBRACK && take(TK_IDENT);
    }
    __device__ bool offset_access(const Symbol& cls) {
        if (!take(TK_IDENT)) return false;
        ts.d_flags[pos-1] = offset_field_marker << 8;
        ts.d_val[pos-1] = cls.inline_callee[0];
        ++offset_fields;
        return true;
    }

    // A qualified local declaration has room for an aggregate initializer
    // in its existing token slots. The omitted trailing member is value-
    // initialized, as required by both checked constructors.
    __device__ bool offset_construct(const Symbol& cls, uint32_t specialization) {
        uint32_t begin = pos;
        Symbol* alias = resolve();
        if (!alias || alias->role != OffsetAlias || alias->label != specialization ||
            pos != begin+3 || !take(TK_IDENT) || !add(OffsetLocal)) return false;
        Symbol& obj = symbols[count-1];
        bool zero = take(TK_LBRACE);
        if (zero) {
            if (!(cls.alternate & DefaultCtor) || !take(TK_RBRACE)) return false;
        } else if (!(cls.alternate & OffsetCtor) || !take(TK_LPAREN) ||
                   !offset_input(cls.first) || !take(TK_RPAREN)) return false;
        if (!take(TK_SEMI)) return false;
        uint32_t dest = begin + (zero ? 1 : 2);
        offset_token(dest, TK_IDENT, alias->name);
        offset_token(dest+1, TK_IDENT, obj.name);
        obj.name = dest+1;
        obj.start = specialization;
        offset_punctuation(dest+2, TK_ASSIGN);
        offset_punctuation(dest+3, TK_LBRACE);
        if (zero) {
            ts.d_kind[dest+4] = TK_INT;
            ts.d_flags[dest+4] = 0;
            ts.d_val[dest+4] = 0;
            ts.d_off[dest+4] = offset_text+10;
            ts.d_len[dest+4] = 1;
        }
        offset_punctuation(dest+5, TK_RBRACE);
        return true;
    }

    __device__ bool offset_body(const Symbol& alias, Scalar result) {
        const Symbol& cls = symbols[alias.start-1];
        unsigned ops = cls.alternate;
        while (kind() != TK_RETURN) {
            Symbol* obj = lookup();
            if (!obj) return false;
            if (obj->role == Namespace) {
                if (!offset_construct(cls, alias.label)) return false;
                continue;
            }
            if (obj->role != OffsetLocal || obj->start != alias.label) return false;
            if (pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_DOT) {
                pos += 2;
                if (!(ops & SetState) || alias.first.record || !named(cls.label) ||
                    !take(TK_LPAREN) || !offset_input(alias.first) || !take(TK_RPAREN) || !take(TK_SEMI))
                    return false;
                use_name(pos-5, cls.inline_callee[1]);
                offset_punctuation(pos-4, TK_ASSIGN);
                ts.d_kind[pos-2] = TK_EXTENSION;
            } else {
                if (!offset_access(cls)) return false;
                bool add = take(TK_ADD_ASSIGN);
                if ((!add && !take(TK_SUB_ASSIGN)) || !(ops & (add ? Increment : Decrement)) ||
                    !offset_input(cls.first) || !take(TK_SEMI)) return false;
            }
        }
        if (!take(TK_RETURN)) return false;
        Symbol* obj = resolve();
        if (obj && obj->role == Alias) {
            if (!(ops & ConvertOffset) || !obj->type.same_as(cls.first) ||
                !result.same_as(cls.first) || !take(TK_IDENT) || !take(TK_LPAREN)) return false;
            ts.d_kind[pos-2] = TK_EXTENSION;
            obj = lookup();
            if (!obj || obj->role != OffsetLocal || obj->start != alias.label || !offset_access(cls))
                return false;
            if (kind() != TK_RPAREN) {
                bool plus = take(TK_PLUS);
                if ((!plus && !take(TK_MINUS)) || !(ops & (plus ? PlusOffset : MinusOffset)) ||
                    !offset_input(cls.first)) return false;
            }
            return take(TK_RPAREN) && take(TK_SEMI);
        }
        if (!obj || obj->role != OffsetLocal || obj->start != alias.label) return false;
        if (pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_DOT) {
            pos += 2;
            if (!(ops & GetState) || alias.first.record || !result.same_as(alias.first) ||
                !named(cls.label) || !empty_args() || !take(TK_SEMI)) return false;
            use_name(pos-4, cls.inline_callee[1]);
            ts.d_kind[pos-3] = ts.d_kind[pos-2] = TK_EXTENSION;
            return true;
        }
        if (!offset_access(cls)) return false;
        TokKind op = kind();
        if (op == TK_MINUS) {
            if (!(ops & Difference) || !result.same_as(cls.first)) return false;
        } else if ((op != TK_EQ && op != TK_NE) || result.kind != Kind::Bool ||
                   !(ops & (op == TK_EQ ? Equal : Unequal))) return false;
        ++pos;
        obj = lookup();
        return obj && obj->role == OffsetLocal && obj->start == alias.label &&
               offset_access(cls) && take(TK_SEMI);
    }

    __device__ bool select_trait(Symbol& trait, const Scalar& arg) {
        if (!(trait.start & trait_argument(arg))) return false;
        unsigned cv = unsigned(arg.is_const) | (unsigned(arg.volatile_base) << 1);
        // For const volatile T the single-qualifier partials alone are
        // ambiguous. Require the matching combined forwarding rule.
        if (cv && !(trait.alternate & (1u << cv))) return false;
        trait.called = true;
        return true;
    }

    __device__ bool trait_layout(Scalar& out) {
        Symbol* alias = resolve();
        if (!alias || alias->role != TraitAlias) return false;
        Symbol& trait = symbols[alias->start];
        uint32_t start = pos++, old_wide = wide, old_narrow = narrow;
        Scalar arg;
        if (!take(TK_LT) || !type(arg, false, true, nullptr, TypeUse::TraitKey) || !take(TK_GT) ||
            !select_trait(trait, arg)) return false;
        out = trait.type;
        wide = old_wide;
        narrow = old_narrow;
        for (uint32_t i = start; i < pos; ++i) {
            ts.d_kind[i] = TK_EXTENSION;
            ts.d_flags[i] = 0;
        }
        ts.d_kind[pos-1] = TK_IDENT;
        use_name(pos-1, symbols[out.record-1].name);
        return true;
    }

    // Only a typedef introduces a bare enum spelling in the downstream
    // C grammar. Preserve the explicit enum keyword on all other uses.
    __device__ bool layout_type(Scalar& t, bool allow_record = false, TypeUse use = TypeUse::Query) {
        if (kind() == TK_ENUM) return enum_type(t);
        if (kind() == TK_IDENT && pos+1 < ts.total_tokens && (ts.d_kind[pos+1] == TK_LT ||
            (ts.d_kind[pos+1] == TK_COLON && pos+4 < ts.total_tokens && ts.d_kind[pos+4] == TK_LT)))
            return trait_layout(t);
        Symbol* alias = enum_heads ? lookup() : nullptr;
        if (alias && alias->role == EnumType && alias->label) {
            t = {};
            t.kind = Kind::Named;
            t.record = uint16_t(alias - symbols + 1);
            ++pos;
            return true;
        }
        return type(t, allow_record, true, nullptr, use);
    }

    __device__ bool enum_value(const Scalar& t) {
        if (kind() != TK_IDENT) return false;
        Enumerator item;
        if (enumerator(pos, item)) {
            if (item.owner != symbols[t.record-1].start || (scope_id && lookup_in(scope_id))) return false;
        } else {
            Symbol* arg = lookup();
            if (!arg || arg->role != Value || !arg->type.same_as(t)) return false;
        }
        ++pos;
        return true;
    }

    __device__ bool integral_value(uint32_t first = 0) {
        Symbol* arg = lookup();
        return arg && arg >= symbols + first && arg->role == Value && arg->type.kind >= Kind::Bool &&
               arg->type.kind <= Kind::ULongLong && ts.d_kind[arg->name+1] != TK_LBRACK &&
               take(TK_IDENT);
    }

    // A checked switch helper can feed an integer wrapper directly. Do
    // not let the generic scalar call parser accept a different enum or a
    // raw integer in place of the tagged argument.
    __device__ bool enum_call(const Symbol& fn, Use use, Scalar target) {
        if (use != NeedValue || target.kind < Kind::Bool || target.kind > Kind::ULongLong ||
            !enum_value(fn.first)) return false;
        for (unsigned i = 1; i < fn.arity; ++i)
            if (!take(TK_COMMA) || (!integer() && !integral_value())) return false;
        return take(TK_RPAREN) && take(TK_SEMI);
    }

    __device__ bool switch_condition(uint32_t globals) {
        take(TK_BANG);
        return integral_value(globals);
    }

    __device__ bool switch_return(const Symbol& fn, uint32_t globals) {
        if (!take(TK_RETURN)) return false;
        if (fn.type.kind == Kind::Named) {
            if (kind() == TK_BANG || (kind() == TK_IDENT && pos+1 < ts.total_tokens &&
                                      ts.d_kind[pos+1] == TK_QUEST)) {
                if (!switch_condition(globals) || !take(TK_QUEST) || !enum_value(fn.type) ||
                    !take(TK_COLON)) return false;
            }
            return enum_value(fn.type) && take(TK_SEMI);
        }
        // Integral results can use arithmetic on the remaining parameters.
        // The backend retains the expression and computes its conversions.
        unsigned depth = 0;
        for (;;) {
            while (take(TK_LPAREN)) if (++depth > 32) return false;
            if (!integer() && !integral_value(globals)) return false;
            while (depth && take(TK_RPAREN)) --depth;
            if (!depth && take(TK_SEMI)) return true;
            if (!take(TK_PLUS) && !take(TK_MINUS) && !take(TK_STAR) &&
                !take(TK_SLASH) && !take(TK_PERCENT)) return false;
        }
    }

    // C linkage, including internal helpers. Retain every case, stacked
    // label and return in the stream. Require a default and no fallthrough
    // from executable statements. No recursive parsing or per-thread table.
    __device__ bool enum_switch(Symbol& fn, uint32_t globals) {
        if (fn.type.kind != Kind::Named &&
            (fn.type.kind < Kind::Bool || fn.type.kind > Kind::ULongLong)) return false;
        if (!enum_type(fn.first) || !add(Value, fn.first)) return false;
        fn.arity = 1;
        while (take(TK_COMMA)) {
            Scalar t;
            if (fn.arity == 3 || !type(t) || t.kind < Kind::Bool || t.kind > Kind::ULongLong ||
                !add(Value, t)) return false;
            fn.trailing[fn.arity - 1] = t;
            ++fn.arity;
        }
        if (!take(TK_RPAREN) || !take(TK_LBRACE)) return false;
        if (take(TK_IF) && (!take(TK_LPAREN) || !switch_condition(globals) ||
            !take(TK_RPAREN) || !switch_return(fn, globals))) return false;
        if (!take(TK_SWITCH) || !take(TK_LPAREN) || lookup() != symbols + globals ||
            !take(TK_IDENT) || !take(TK_RPAREN) || !take(TK_LBRACE)) return false;

        // Borrow the free name tail for this switch, then reuse it on the
        // next declaration. Key by value, so aliased case labels collide.
        constexpr unsigned slots = 512, bytes = slots * sizeof(int32_t);
        if (next_name >= ts.src_cap || ts.src_cap - next_name < bytes) return false;
        char* cases = ts.d_src + next_name;
        memset(cases, 0, bytes);
        unsigned labels = 0;
        bool fallback = false, zero = false;
        while (kind() != TK_RBRACE) {
            do {
                if (take(TK_CASE)) {
                    Enumerator item;
                    if (labels++ == slots/2 || kind() != TK_IDENT || !enumerator(pos, item) ||
                        item.owner != symbols[fn.first.record-1].start) return false;
                    ++pos;
                    if (!item.value) {
                        if (zero) return false;
                        zero = true;
                    } else {
                        unsigned slot = uint32_t(item.value) & (slots-1);
                        for (;;) {
                            int32_t seen;
                            char* dst = cases + slot*sizeof(seen);
                            memcpy(&seen, dst, sizeof(seen));
                            if (!seen) { memcpy(dst, &item.value, sizeof(seen)); break; }
                            if (seen == item.value) return false;
                            slot = (slot+1) & (slots-1);
                        }
                    }
                } else if (!fallback && take(TK_DEFAULT)) fallback = true;
                else return false;
                if (!take(TK_COLON)) return false;
            } while (kind() == TK_CASE || kind() == TK_DEFAULT);
            if (!switch_return(fn, globals)) return false;
        }
        if (!labels || !fallback || !take(TK_RBRACE) || !take(TK_RBRACE)) return false;
        fn.role = Definition;
        pop_symbols(globals);
        return true;
    }

    // For the supported AAPCS64 scalar types, size equals alignment.
    __device__ unsigned scalar_layout(Scalar t) const {
        if (t.pointers) return 8;
        switch (t.kind == Kind::Named && t.base != Kind::Invalid ? t.base : t.kind) {
        case Kind::Bool: case Kind::Char: case Kind::SChar: case Kind::UChar: return 1;
        case Kind::Short: case Kind::UShort: case Kind::Char16: case Kind::BFloat16: return 2;
        case Kind::WChar: return short_wchar ? 2 : 4;
        case Kind::Int: case Kind::UInt: case Kind::Float: case Kind::Float32:
        case Kind::Char32: case Kind::Named: return 4;
        case Kind::Long: case Kind::ULong: case Kind::LongLong: case Kind::ULongLong:
        case Kind::Double: case Kind::Float64: case Kind::Float32x: case Kind::NullPtr: return 8;
        case Kind::Int128: case Kind::UInt128:
        case Kind::LongDouble: case Kind::Float128: case Kind::Float64x: return 16;
        default: return 0;
        }
    }

    // Keep the C typedef and its declarator intact. A record field or
    // layout query sees the entire array, never a parameter pointer.
    __device__ bool array_alias(Scalar element) {
        if (element.kind == Kind::Void || element.kind == Kind::NullPtr || element.restricted ||
            element.layout_only() || !scalar_layout(element)) return false;
        uint32_t name = pos++;
        unsigned bound;
        if (!take(TK_LBRACK) || !field_bound(&bound) || !take(TK_SEMI)) return false;
        // A new name is invisible inside its own declarator.
        uint32_t end = pos;
        pos = name;
        if (Symbol* prior = lookup_in(scope_id)) {
            if (prior->role != ArrayAlias || !prior->first.same_as(element) ||
                prior->label != bound) return false;
            use_name(name, prior->name);
        } else {
            if (!add(ArrayAlias)) return false;
            Symbol& alias = symbols[count-1];
            alias.first = element;
            alias.type.record = count;
            alias.label = bound;
            if (scope_id && !alias_name(alias)) return false;
        }
        pos = end;
        return true;
    }

    // The canonical record holds the typedef alignment across aliases and imports.
    __device__ unsigned record_alignment(Scalar t) const {
        return t.by_value() && symbols[t.record-1].role == Record ? symbols[t.record-1].label : 0;
    }

    __device__ unsigned layout_size(Scalar t, bool alignment = false) const {
        if (alignment) {
            if (unsigned a = record_alignment(t)) return a;
        }
        if (!t.pointers && t.record && symbols[t.record-1].role == ArrayAlias) {
            const Symbol& alias = symbols[t.record-1];
            return scalar_layout(alias.first) * (alignment ? 1 : alias.label);
        }
        return scalar_layout(t);
    }

    // Leave the expression intact for backend layout. Validate parentheses
    // and precedence without recursion. Keeping every intermediate in the
    // range [0,65535] avoids signed overflow and unsigned wraparound.
    __device__ bool field_bound(unsigned* result = nullptr) {
        struct Frame {
            unsigned total, term;
            bool subtract, divide;
        };
        Frame outer[8], f{0, 1, false, false};
        unsigned depth = 0;
        for (unsigned i = 0; i < 32; ++i) {
            while (take(TK_LPAREN)) {
                // All supported scalar sizes fit in int.
                if (take(TK_INT_KW)) {
                    if (!take(TK_RPAREN) || kind() != TK_SIZEOF) return false;
                    break;
                }
                if (depth == 8) return false;
                outer[depth++] = f;
                f = {0, 1, false, false};
            }
            unsigned value;
            if (take(TK_SIZEOF)) {
                Scalar t;
                if (!take(TK_LPAREN) || !layout_type(t) || !take(TK_RPAREN)) return false;
                value = layout_size(t);
                if (!value || value > 65535) return false;
            } else {
                // A longer spelling may already have wrapped in the lexer.
                if (!integer() || ts.d_len[pos-1] > 16 || ts.d_val[pos-1] > 65535) return false;
                value = unsigned(ts.d_val[pos-1]);
            }
            for (;;) {
                if (f.divide && !value) return false;
                f.term = f.divide ? f.term / value : f.term * value;
                if (f.term > 65535) return false;
                f.divide = take(TK_SLASH);
                if (f.divide || take(TK_STAR)) break;
                if (f.subtract && f.term > f.total) return false;
                f.total = f.subtract ? f.total - f.term : f.total + f.term;
                if (f.total > 65535) return false;
                if (!depth && take(TK_RBRACK)) {
                    if (result) *result = f.total;
                    return f.total != 0;
                }
                if (depth && take(TK_RPAREN)) {
                    value = f.total;
                    f = outer[--depth];
                    continue;
                }
                f.subtract = take(TK_MINUS);
                if (!f.subtract && !take(TK_PLUS)) return false;
                f.term = 1;
                break;
            }
        }
        return false;
    }

    // C-compatible header records, including the unnamed max_align_t and
    // nested unions in libc typedefs. Leave the fields and layout to the
    // declaration pass. Track a narrow integer-pair ABI for forwarding.
    __device__ bool record(bool alias) {
        bool pair = alias && ts.d_kind[pos-1] == TK_STRUCT;
        Scalar component{};
        unsigned owner = 0;
        if (kind() == TK_IDENT) {
            if (!tag()) return false;
            owner = last_tag;
            if (kind() != TK_LBRACE) {
                if (!alias) return kind() == TK_SEMI;
                if (!take(TK_STAR)) {
                    if (!add(Opaque)) return false;
                    symbols[count-1].tag_id = owner;
                    return true;
                }
                Scalar pointer{};
                pointer.pointers = 1;
                pointer.direct_tag = true;
                pointer.tag_index = owner-1;
                pointer.is_const = take(TK_CONST);
                return add(Alias, pointer);
            }
        } else if (!alias) return false;
        if (!take(TK_LBRACE)) return false;
        uint32_t bases[8];
        unsigned depth = 1;
        bases[0] = count;
        for (;;) {
            if (take(TK_EXTENSION) && kind() == TK_RBRACE) return false;
            const uint32_t field_start = pos;
            Scalar field{};
            if (take(TK_RBRACE)) {
                // A nonzero unnamed bit-field also occupies storage, even
                // when the record has no names in the local symbol table.
                if (ts.d_kind[pos-2] != TK_SEMI) return false;
                pair = pair && depth == 1 && count == bases[0]+2;
                pop_symbols(bases[--depth]);
                if (!depth) {
                    if (owner) complete_tags |= 1ull << (owner - 1);
                    if (!alias) return true;
                    // add() reuses the first field's temporary symbol.
                    uint32_t first = pair ? symbols[count].name : 0;
                    uint32_t second = pair ? symbols[count+1].name : 0;
                    if (!add(Record)) return false;
                    if (pair) {
                        Symbol& record = symbols[count-1];
                        record.first = component;
                        record.inline_callee[0] = first;
                        record.inline_callee[1] = second;
                    }
                    symbols[count-1].tag_id = owner;
                    return true;
                }
            } else if (take(TK_STRUCT) || take(TK_UNION)) {
                if (kind() == TK_IDENT) {
                    if (!tag()) return false;
                    // Pointers can refer to a forward declaration, but
                    // embedded fields require a previously closed record.
                    if (!take(TK_STAR)) {
                        if (!(complete_tags & (1ull << (last_tag - 1)))) return false;
                    } else {
                        for (unsigned pointers = 1; take(TK_STAR); ++pointers)
                            if (pointers == 8) return false;
                    }
                } else {
                    if (depth == 8 || !take(TK_LBRACE)) return false;
                    bases[depth++] = count;
                    continue;
                }
            } else if (!layout_type(field, true, TypeUse::Layout) ||
                       (field.layout_only() && field.kind != Kind::LongDouble)) return false;
            // A named function pointer occupies one field. The declaration
            // pass needs the complete declarator and its argument types.
            bool callback = take(TK_LPAREN);
            if (callback) {
                if (field.layout_only() || field.wide_integer() || field.record || field.kind == Kind::NullPtr ||
                    (field.kind == Kind::Invalid && !field.pointers) ||
                    !take(TK_STAR) || kind() != TK_IDENT) return false;
            } else if (field.kind == Kind::Void) return false;
            const uint32_t field_end = pos;
            if (kind() == TK_COLON) {
                if (field.is_const) return false;
            } else if (!add(Value)) return false;
            if (pair) {
                if (count == bases[0]+1) component = field;
                pair = depth == 1 && kind() == TK_SEMI && !field.is_const && !field.volatile_base &&
                       (field.kind == Kind::Int || field.kind == Kind::Long || field.kind == Kind::LongLong) &&
                       field.same_as(component);
            }
            if (take(TK_ATTRIBUTE)) {
                // GCC's max_align_t repeats each field type in its natural
                // alignment attribute. Require the exact type and preserve
                // the expression for the declaration pass.
                if (callback || ts.d_kind[field_start] == TK_RBRACE || !take(TK_LPAREN) || !take(TK_LPAREN) ||
                    !spelling("__aligned__") || !take(TK_IDENT) || !take(TK_LPAREN) ||
                    !take(TK_ALIGNOF) || !take(TK_LPAREN)) return false;
                for (uint32_t i = field_start; i < field_end; ++i) {
                    if (kind() == TK_EOF || !same(i, pos) ||
                        (kind() == TK_IDENT && (ts.d_flags[i] & TF_WIDE))) return false;
                    ++pos;
                }
                for (unsigned i = 0; i < 4; ++i)
                    if (!take(TK_RPAREN)) return false;
            }
            if (callback) {
                if (!take(TK_RPAREN) || !callback_parameters()) return false;
            } else if (take(TK_COLON)) {
                if ((field.kind != Kind::Int && field.kind != Kind::UInt) || !integer() ||
                    ts.d_len[pos-1] > 16 || !ts.d_val[pos-1] || ts.d_val[pos-1] > 32) return false;
            } else if (take(TK_LBRACK)) {
                // A stricter typedef alignment may not divide the record stride.
                if (record_alignment(field) || !field_bound()) return false;
            }
            if (!take(TK_SEMI)) return false;
        }
    }

    // Keep the full callback signature for backend type indexing and
    // give names in its parameter list prototype scope.
    __device__ bool callback_parameters(Symbol* signature = nullptr) {
        if (!take(TK_LPAREN)) return false;
        uint32_t globals = count;
        unsigned arity = 0;
        if (kind() != TK_RPAREN) {
            do {
                uint32_t start = pos;
                Scalar t;
                if (!type(t)) return false;
                if (!arity && pos == start+1 && ts.d_kind[start] == TK_VOID && kind() == TK_RPAREN) break;
                if (t.kind == Kind::Void || arity == max_params) return false;
                if (signature) {
                    if (!arity) signature->first = t;
                    else if (arity <= 2) signature->trailing[arity-1] = t;
                }
                if (kind() == TK_IDENT && !add(Value, t)) return false;
                ++arity;
            } while (take(TK_COMMA));
        }
        if (signature) signature->arity = arity;
        pop_symbols(globals);
        return take(TK_RPAREN);
    }

    // A named parameter with an explicit declarator owns its signature.
    // Parameters declared through a typedef refer to the original instead.
    __device__ bool callback_pointer(Scalar result, bool alias) {
        if (result.layout_only() || result.record || result.kind == Kind::NullPtr ||
            !take(TK_LPAREN) || !take(TK_STAR)) return false;
        Symbol* signature = nullptr;
        if (alias || kind() == TK_IDENT) {
            if (!add(alias ? CallbackType : Callback, result)) return false;
            signature = &symbols[count-1];
            signature->start = count - 1;
        }
        return take(TK_RPAREN) && callback_parameters(signature);
    }

    // Scalar has no function-pointer kind. Compare the result and every
    // argument explicitly, rejecting signatures longer than our storage.
    __device__ bool same_callback(const Symbol& arg, const Symbol& expected) const {
        if (arg.role != Callback) return false;
        const Symbol& actual = symbols[arg.start];
        if (actual.arity > 3 || actual.arity != expected.arity ||
            !actual.type.same_as(expected.type)) return false;
        for (unsigned i = 0; i < actual.arity; ++i) {
            const Scalar& a = i ? actual.trailing[i-1] : actual.first;
            const Scalar& b = i ? expected.trailing[i-1] : expected.first;
            if (!a.same_as(b)) return false;
        }
        return true;
    }

    // A C wrapper may pass named parameters directly to a prototype
    // containing callback typedefs. Revisit the parameter types because
    // signatures with more than three arguments don't fit in Symbol.
    __device__ bool callback_forward(const Symbol& fn, unsigned globals) {
        Symbol* dest = lookup();
        if (count != globals+fn.arity || fn.inner_restrict || !dest || dest == &fn ||
            dest->role != Function || dest->cxx || !dest->callback_parameter ||
            dest->arity != fn.arity || dest->variadic || dest->array_parameter ||
            dest->records || dest->inner_restrict || dest->no_return ||
            !dest->type.same_as(fn.type)) return false;
        uint32_t call = pos, old_wide = wide, old_narrow = narrow;
        pos = dest->name+2;
        for (unsigned i = 0; i < fn.arity; ++i) {
            const Symbol& arg = symbols[globals+i];
            Scalar expected;
            Symbol* alias = nullptr;
            if ((i && !take(TK_COMMA)) || !type(expected, false, false, &alias, TypeUse::Parameter))
                return false;
            if (alias ? !same_callback(arg, *alias) :
                (arg.role != Value || !same_parameter(arg.type, expected))) return false;
            take(TK_IDENT);
        }
        if (!take(TK_RPAREN)) return false;
        wide = old_wide;
        narrow = old_narrow;
        pos = call;
        if (!take(TK_IDENT) || !take(TK_LPAREN)) return false;
        for (unsigned i = 0; i < fn.arity; ++i)
            if ((i && !take(TK_COMMA)) || !take_binding(symbols+globals+i)) return false;
        return take(TK_RPAREN) && take(TK_SEMI) && take(TK_RBRACE) && mark_called(*dest, call);
    }

    // Only definitions with static initialization. Imported C++ thread
    // locals can require initialization wrappers, even for scalar types.
    __device__ bool thread_definition() {
        mark_visibility(pos, visibility);
        ts.d_kind[pos++] = TK_THREAD;
        Scalar result;
        if (!type(result) || result.kind == Kind::NullPtr) return false;
        if (take(TK_LPAREN)) {
            if (!take(TK_STAR) || !add(Callback, result) || !take(TK_RPAREN) || !take(TK_LPAREN)) return false;
            Symbol& fn = symbols[count-1];
            if (kind() != TK_RPAREN) {
                do {
                    Scalar param;
                    if (!type(param) || param.kind == Kind::Void || param.kind == Kind::NullPtr ||
                        fn.arity == max_params) return false;
                    ++fn.arity;
                } while (take(TK_COMMA));
            }
            return take(TK_RPAREN) && take(TK_SEMI);
        }
        if (result.kind == Kind::Void || result.is_const || !add(ThreadValue, result)) return false;
        if (take(TK_ASSIGN)) {
            if (result.kind == Kind::Float || result.kind == Kind::Double || !integer() ||
                (result.kind == Kind::Invalid && ts.d_val[pos-1]) ||
                (result.kind == Kind::Bool && ts.d_val[pos-1] > 1)) return false;
        }
        return take(TK_SEMI);
    }

    // Distinct typedefs can name the same struct or union. Match the
    // original tag for the deallocator contract and its calls, retaining
    // exact typedef identities for layout and by-value arguments.
    __device__ unsigned pointer_tag(Scalar t) const {
        if (t.direct_tag) return t.tag_index+1;
        if (!t.record) return 0;
        const Symbol& type = symbols[t.record-1];
        return type.role == Opaque || type.role == Record ? type.tag_id : 0;
    }

    __device__ bool record_match(Scalar arg, Scalar result, bool tagged) const {
        if (arg.pointers && arg.base == Kind::Invalid && !arg.record && !(tagged && arg.direct_tag))
            return false;
        if (arg.same_as(result)) return true;
        if (!tagged || arg.pointers != 1 || result.pointers != 1) return false;
        unsigned id = pointer_tag(arg);
        if (!id || id != pointer_tag(result)) return false;
        arg.record = result.record;
        arg.direct_tag = result.direct_tag;
        arg.tag_index = result.tag_index;
        return arg.same_as(result);
    }

    // Header prototypes use nonthrowing declarations with GNU access
    // contracts. They do not change the call ABI. Keep the attributes in
    // the token stream and reject unknown names, arguments and definitions.
    __device__ bool prototype_suffix(Symbol& fn, bool prior, bool needs_label, bool entry, bool inlined,
                                     uint64_t strings, uint64_t integral, uint64_t pointers) {
        const uint32_t start = pos;
        bool nothrow = kind() == TK_IDENT && spelling("noexcept");
        if (prior && nothrow != fn.nothrow) return false;
        fn.nothrow = nothrow;
        if (nothrow) {
            ++pos;
            if (take(TK_LPAREN)) {
                if (kind() != TK_IDENT || !spelling("true")) return false;
                ++pos;
                if (!take(TK_RPAREN)) return false;
            }
            for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_EXTENSION;
        }
        if (inlined) return kind() == TK_LBRACE;
        if (take(TK_ASM)) {
            if (entry || fn.internal || fn.role == Definition || !take(TK_LPAREN)) return false;
            // Accept a literal identifier, optionally prefixed by an empty
            // string as in GNU libc redirects. Leave assembly spelling intact
            // for the declaration pass and ELF writer.
            if (kind() == TK_STR && spelling("\"\"")) ++pos;
            uint32_t label = pos;
            if (!take(TK_STR) || !take(TK_RPAREN)) return false;
            uint32_t len = ts.d_len[label];
            const char* text = ts.d_src + ts.d_off[label];
            if (len < 3 || text[0] != '"' || text[len-1] != '"' ||
                len - 2 > a64_mangle::detail::MaxId) return false;
            for (uint32_t i = 1; i + 1 < len; ++i) {
                char c = text[i];
                if (c != '_' && !(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') &&
                    !(i > 1 && is_digit_ch(c))) return false;
            }
            if (fn.label && !dev_streq(text, len, ts.d_src + ts.d_off[fn.label], ts.d_len[fn.label]))
                return false;
            if (!fn.label && needs_label) return false;
            fn.label = label;
        } else if (needs_label) return false;
        const uint32_t attributes_start = pos;
        while (take(TK_ATTRIBUTE)) {
            if (!take(TK_LPAREN) || !take(TK_LPAREN)) return false;
            if (spelling("__pure__") || spelling("__const__") || spelling("__cold__")) ++pos;
            else if (spelling("__deprecated__") || spelling("deprecated")) {
                if (!deprecation_attribute(fn)) return false;
            } else if (spelling("__format__") || spelling("format")) {
                ++pos;
                // GNU accepts plain and reserved spellings independently
                // for the attribute and the format family.
                if (!take(TK_LPAREN) || !(spelling("__printf__") || spelling("printf") ||
                    spelling("__scanf__") || spelling("scanf")) || !take(TK_IDENT) ||
                    !take(TK_COMMA) || !word_literal(32)) return false;
                uint64_t fmt = ts.d_val[pos-1];
                if (!fmt || fmt > fn.arity || !(strings & (1ull << (fmt-1)))) return false;
                if (!take(TK_COMMA) || !word_literal(32) ||
                    ts.d_val[pos-1] != (fn.variadic ? fn.arity+1u : 0u) || !take(TK_RPAREN))
                    return false;
            } else if (spelling("__warn_unused_result__")) {
                if (fn.type.kind == Kind::Void) return false;
                fn.must_use = true;
                ++pos;
            } else if (spelling("__returns_twice__") || spelling("returns_twice")) {
                // The AArch64 call path cannot yet preserve live state
                // across a second return. Admit only unused C declarations,
                // retaining the attribute and reserving their linker names.
                if (prior || fn.cxx || fn.internal || fn.role != Function || fn.type.kind != Kind::Int ||
                    fn.variadic || fn.callback_parameter || fn.records || pos != attributes_start+3 ||
                    !take(TK_IDENT) || !take(TK_RPAREN) || !take(TK_RPAREN) || kind() != TK_SEMI) return false;
                fn.role = ReturnsTwice;
                fn.prototype_only = true;
                fn.start = returns_twice;
                returns_twice = uint16_t(&fn - symbols + 1);
                return true;
            } else if (spelling("__noreturn__")) {
                if (fn.type.kind != Kind::Void || fn.role == Definition) return false;
                fn.no_return = true;
                ++pos;
            } else if (fn.type.pointers && (spelling("__alloc_size__") || spelling("__alloc_align__"))) {
                bool size = spelling("__alloc_size__");
                ++pos;
                if (!take(TK_LPAREN)) return false;
                // These indices count fixed parameters from one. A size
                // may be the product of two integral arguments.
                for (unsigned i = 0; ; ++i) {
                    if (!integer() || ts.d_len[pos-1] > 16) return false;
                    uint64_t index = ts.d_val[pos-1];
                    if (!index || index > fn.arity || !(integral & (1ull << (index-1)))) return false;
                    if (take(TK_RPAREN)) break;
                    if (!size || i || !take(TK_COMMA)) return false;
                }
            } else if (fn.type.pointers && spelling("__malloc__")) {
                ++pos;
                if (take(TK_LPAREN)) {
                    Symbol* release = lookup();
                    if (release) {
                        // A reallocating function can be its own
                        // deallocator once its prototype is in scope.
                        if ((release == &fn ? !prior : release->arity != 1) ||
                            release->cxx || !release->takes_pointer ||
                            (release->role != Function && release->role != Definition)) return false;
                        Scalar p = release->first;
                        p.is_const = p.restricted = false;
                        if (!(p.pointers == 1 && p.base == Kind::Void)) {
                            if (!record_match(p, fn.type, true)) return false;
                            // Keep tagged handles checked at every direct
                            // call, including calls through imported names.
                            if (pointer_tag(p)) {
                                if (fn.cxx || release->variadic || release->array_parameter ||
                                    (release->called && !(release->tag_id & tagged_contract)) ||
                                    (fn.called && !(fn.tag_id & tagged_contract))) return false;
                                fn.tag_id |= tagged_contract;
                                release->tag_id |= tagged_contract;
                            }
                        }
                    } else if (!spelling("__builtin_free")) return false;
                    ++pos;
                    if (!take(TK_COMMA) || !integer() || ts.d_val[pos-1] != 1 || !take(TK_RPAREN))
                        return false;
                }
            } else {
                bool plain = spelling("access");
                bool access = plain || spelling("__access__");
                if (!access && !spelling("__nonnull__")) return false;
                ++pos;
                if (!take(TK_LPAREN)) return false;
                bool none = access && (spelling("none") || spelling("__none__"));
                if (access) {
                    if (none) {
                        if (fn.cxx || (fn.tag_id & memory_access)) return false;
                        fn.tag_id |= no_access;
                    } else {
                        if (plain || (fn.tag_id & no_access) || (!spelling("__write_only__") &&
                            !spelling("__read_only__") && !spelling("__read_write__"))) return false;
                        if (!fn.cxx) fn.tag_id |= memory_access;
                    }
                    if (!take(TK_IDENT) || !take(TK_COMMA)) return false;
                }
                unsigned n = 0;
                do {
                    if (!integer() || !ts.d_val[pos-1] || ts.d_val[pos-1] > fn.arity) return false;
                    // Unsized access(none) names an object pointer but
                    // implies neither a dereference nor a non-null contract.
                    if (none) {
                        if (n || ts.d_len[pos-1] > 16 || !(pointers & (1ull << (ts.d_val[pos-1]-1)))) return false;
                        ++n;
                        continue;
                    }
                    // Preserve non-null and buffer access requirements across
                    // subsequent declarations, including asm redirects.
                    if (!fn.cxx && (fn.arity == 3 || fn.arity == 4) && (!access || !n) &&
                        (ts.d_val[pos-1] == 1 || ts.d_val[pos-1] == 3)) {
                        unsigned bit = 1u << (ts.d_val[pos-1]-1);
                        if (fn.tag_id & (bit << 4)) return false;
                        fn.tag_id |= bit;
                    }
                    if (ts.d_val[pos-1] == 2) {
                        if (fn.null_forwarded) return false;
                        fn.requires_second = true;
                    }
                    ++n;
                } while (take(TK_COMMA));
                if ((access && n > 2) || !take(TK_RPAREN)) return false;
            }
            if (!take(TK_RPAREN) || !take(TK_RPAREN)) return false;
        }
        return start == pos || kind() == TK_SEMI;
    }

    __device__ bool inline_attributes(bool& always) {
        bool gnu = false;
        while (take(TK_ATTRIBUTE)) {
            if (!take(TK_LPAREN) || !take(TK_LPAREN)) return false;
            do {
                if (!always && spelling("__always_inline__")) always = true;
                else if (!gnu && spelling("__gnu_inline__")) gnu = true;
                else return false;
                ++pos;
            } while (take(TK_COMMA));
            if (!take(TK_RPAREN) || !take(TK_RPAREN)) return false;
        }
        return gnu;
    }

    // Keep a GNU inline-only C definition and its external prototype as
    // distinct backend symbols. Bind subsequent direct calls to the private
    // body. No indirect/address-taking uses are permitted by this grammar.
    __device__ bool c_inline_body(Symbol& fn, uint32_t name) {
        const char prefix[] = "_Z_gnu_inline_"; // _Z is reserved by the parser
        constexpr unsigned n = sizeof(prefix)-1;
        if (fn.len > a64_mangle::detail::MaxId || next_name >= ts.src_cap ||
            n + fn.len >= ts.src_cap - next_name) return false;
        char* dst = ts.d_src + next_name;
        for (unsigned i = 0; i < n; ++i) dst[i] = prefix[i];
        for (unsigned i = 0; i < fn.len; ++i) dst[n+i] = ts.d_src[fn.off+i];
        dst[n+fn.len] = 0;
        ts.d_off[name] = next_name;
        ts.d_len[name] = n + fn.len;
        ts.d_val[name] = fnv1a_hash(dst, n + fn.len);
        next_name += n + fn.len + 1;
        fn.inline_callee[0] = name;
        return true;
    }

    // GNU __null is a pointer-sized zero. Only lower it when the
    // enclosing cast or return type already requires a pointer.
    __device__ bool null_pointer() {
        // A void pointer cast is valid for a void* return and beneath
        // the explicit output-pointer cast. Preserve it for the backend.
        if (take(TK_LPAREN)) {
            unsigned groups = 0;
            while (take(TK_LPAREN)) if (++groups > 8) return false;
            if (!take(TK_VOID) || !take(TK_STAR) || !take(TK_RPAREN) ||
                !integer() || ts.d_len[pos-1] > 16 || ts.d_val[pos-1]) return false;
            for (unsigned i = 0; i < groups; ++i) if (!take(TK_RPAREN)) return false;
            return true;
        }
        if (kind() != TK_IDENT || !spelling("__null")) return null_literal();
        ts.d_kind[pos] = TK_INT;
        ts.d_flags[pos] = TF_LONG;
        ts.d_val[pos++] = 0;
        return true;
    }

    // A comparison loop works with read-only data, unsigned sizes and
    // a typed indirect call. Nothing in the loop is elided or synthesized.
    enum class LoopType : uint8_t { Invalid, Data, Bytes, Size, Integer, Result };
    __device__ LoopType loop_type(Scalar t) const {
        if (t.is_const || t.restricted || t.volatile_base) return LoopType::Invalid;
        if (t.kind == Kind::ULong) return LoopType::Size;
        if (t.kind == Kind::Int) return LoopType::Integer;
        if (t.pointers != 1) return LoopType::Invalid;
        if (t.base == Kind::Void) return t.const_mask ? LoopType::Data : LoopType::Result;
        if (t.base == Kind::Char && t.const_mask) return LoopType::Bytes;
        return LoopType::Invalid;
    }

    __device__ LoopType loop_operand(uint32_t globals, unsigned ready) {
        Symbol* s = lookup();
        if (!s || s < symbols+globals || s->role != Value ||
            !(ready & (1u << (s-symbols-globals)))) return LoopType::Invalid;
        ++pos;
        return loop_type(s->type);
    }

    __device__ bool shift_count() {
        return integer() && ts.d_len[pos-1] <= 16 && ts.d_val[pos-1] && ts.d_val[pos-1] < 64;
    }

    // Fully grouped expressions have at most one binary operator per
    // level. A cast binds to its operand before the enclosing operation.
    __device__ LoopType address_expression(uint32_t globals, unsigned ready) {
        using T = LoopType;
        struct Frame { T lhs, cast; TokKind op; };
        Frame outer[16], f{};
        unsigned depth = 0;
        for (;;) {
            while (take(TK_LPAREN)) {
                if (kind() == TK_CONST || kind() == TK_VOID) {
                    Scalar t;
                    if (f.cast != T::Invalid || !type(t) || !take(TK_RPAREN)) return T::Invalid;
                    f.cast = loop_type(t);
                    if (f.cast != T::Bytes && f.cast != T::Data && f.cast != T::Result)
                        return T::Invalid;
                } else {
                    if (depth == 16) return T::Invalid;
                    outer[depth++] = f;
                    f = {};
                }
            }
            T value = loop_operand(globals, ready);
            if (value != T::Data && value != T::Bytes && value != T::Size) return T::Invalid;
            for (;;) {
                if (f.cast != T::Invalid) {
                    if (value != T::Data && value != T::Bytes) return T::Invalid;
                    value = f.cast;
                }
                if (f.lhs != T::Invalid) {
                    if (value != T::Size) return T::Invalid;
                    if (f.op == TK_PLUS && f.lhs == T::Bytes) value = T::Bytes;
                    else if (f.op != TK_STAR || f.lhs != T::Size) return T::Invalid;
                } else if (kind() == TK_PLUS || kind() == TK_STAR) {
                    f = {value, T::Invalid, kind()};
                    ++pos;
                    break;
                } else if (take(TK_SHR)) {
                    if (value != T::Size || !shift_count()) return T::Invalid;
                }
                if (!depth) return value;
                if (!take(TK_RPAREN)) return T::Invalid;
                f = outer[--depth];
            }
        }
    }

    __device__ bool comparison_body(Symbol& fn, uint32_t globals) {
        using T = LoopType;
        if (fn.arity != 5 || count != globals + 5 || loop_type(fn.type) != T::Result) return false;
        Symbol* args = symbols + globals;
        for (unsigned i = 0; i < 4; ++i)
            if (args[i].role != Value || loop_type(args[i].type) != (i < 2 ? T::Data : T::Size)) return false;
        if (args[4].role != Callback) return false;
        const Symbol& cb = symbols[args[4].start];
        if (cb.role != CallbackType || cb.arity != 2 || loop_type(cb.type) != T::Integer ||
            loop_type(cb.first) != T::Data || loop_type(cb.trailing[0]) != T::Data) return false;

        // A wrapper may forward all parameters to a previously checked
        // definition with the same signature and callback type.
        if (take(TK_RETURN)) {
            Symbol* target = lookup();
            if (!target || target == &fn || target->role != Definition || !target->callback_parameter ||
                target->arity != fn.arity || !take(TK_IDENT) || !take(TK_LPAREN)) return false;
            if (!mark_called(*target, pos-2)) return false;
            if (target->inline_callee[0]) use_name(pos-2, target->inline_callee[0]);
            for (unsigned i = 0; i < 5; ++i)
                if ((i && !take(TK_COMMA)) || lookup() != args+i || !take(TK_IDENT)) return false;
            return take(TK_RPAREN) && take(TK_SEMI) && take(TK_RBRACE);
        }

        while (kind() != TK_WHILE) {
            Scalar t;
            if (count-globals == 16 || !type(t) ||
                (loop_type(t) != T::Data && loop_type(t) != T::Integer) ||
                !add(Value, t) || !take(TK_SEMI)) return false;
        }
        ++pos;
        if (!take(TK_LPAREN)) return false;
        Symbol* length = lookup();
        if ((length != args+2 && length != args+3) || !take(TK_IDENT) ||
            !take(TK_RPAREN) || !take(TK_LBRACE)) return false;

        // Four initialized data/size arguments. A conditional write
        // cannot establish initialization beyond the branch.
        unsigned ready = 0xf, before_branch = 0;
        bool compared = false, decremented = false;
        for (;;) {
            if (take(TK_IF)) {
                if (before_branch || !take(TK_LPAREN) || loop_operand(globals, ready) != T::Integer ||
                    kind() < TK_LT || kind() > TK_NE) return false;
                ++pos;
                if (!integer() || ts.d_len[pos-1] > 16 || ts.d_val[pos-1] ||
                    !take(TK_RPAREN) || !take(TK_LBRACE)) return false;
                before_branch = ready;
            } else if (before_branch && take(TK_RBRACE)) {
                ready = before_branch;
                before_branch = 0;
            } else if (take(TK_RETURN)) {
                if (!before_branch || address_expression(globals, ready) != T::Result ||
                    !take(TK_SEMI) || kind() != TK_RBRACE) return false;
            } else if (take(TK_DEC)) {
                if (decremented || lookup() != length || !take(TK_IDENT) || !take(TK_SEMI)) return false;
                decremented = true;
            } else {
                Symbol* lhs = lookup();
                if (!lhs || lhs < args || lhs->role != Value || !take(TK_IDENT)) return false;
                // A nonzero unsigned count may be decremented at most once
                // before the unconditional shift ending every iteration.
                if (lhs == length) {
                    if (before_branch || !compared || !take(TK_SHR_ASSIGN) || !shift_count() ||
                        !take(TK_SEMI) || !take(TK_RBRACE)) return false;
                    break;
                }
                if (!take(TK_ASSIGN)) return false;
                T type = loop_type(lhs->type);
                if (type == T::Integer) {
                    bool indirect = take(TK_LPAREN);
                    if ((indirect && !take(TK_STAR)) || lookup() != args+4 || !take(TK_IDENT) ||
                        (indirect && !take(TK_RPAREN)) || !take(TK_LPAREN) ||
                        loop_operand(globals, ready) != T::Data || !take(TK_COMMA) ||
                        loop_operand(globals, ready) != T::Data || !take(TK_RPAREN)) return false;
                    if (!before_branch) compared = true;
                } else if (type == T::Data) {
                    T value = address_expression(globals, ready);
                    if (value != T::Data && value != T::Bytes) return false;
                } else return false;
                if (!take(TK_SEMI)) return false;
                ready |= 1u << (lhs-args);
            }
        }
        return take(TK_RETURN) && null_pointer() && take(TK_SEMI) && take(TK_RBRACE);
    }

    // Keep the complete inline body and bind its external arm to the
    // matching asm redirect. Every operand must read the same parameter.
    __device__ bool guarded_conversion(Symbol& fn, uint32_t globals) {
        if (fn.cxx || fn.internal || !fn.nothrow || fn.arity != 1 || count != globals+1 ||
            fn.first.is_const || fn.type.is_const ||
            !((fn.first.kind == Kind::Int && fn.type.kind == Kind::UInt) ||
              (fn.first.kind == Kind::UInt && fn.type.kind == Kind::Int))) return false;
        Symbol* arg = symbols+globals;
        if (!take(TK_LPAREN) || !take(TK_BUILTIN_CONSTANT_P) || !take(TK_LPAREN) ||
            lookup() != arg || !take(TK_IDENT) || !take(TK_RPAREN) ||
            !take(TK_LAND) || lookup() != arg || !take(TK_IDENT) || !take(TK_GE) ||
            !ascii_character()) return false;
        uint32_t low = pos-1;
        if (!take(TK_LAND) || lookup() != arg || !take(TK_IDENT) || !take(TK_LE) ||
            !ascii_character()) return false;
        uint32_t high = pos-1;
        if (ts.d_flags[low] != ts.d_flags[high] || ts.d_val[low] > ts.d_val[high]) return false;
        Scalar result;
        if (!take(TK_QUEST) || !take(TK_LPAREN) || !type(result) || !result.same_as(fn.type) ||
            !take(TK_RPAREN) || lookup() != arg || !take(TK_IDENT) || !take(TK_COLON)) return false;
        uint32_t call = pos;
        Symbol* external = lookup();
        if (!external || external->role != Function || external->internal || external->cxx ||
            !external->label || external->arity != 1 || external->variadic || external->prototype_only ||
            external->array_parameter || external->no_return || !external->type.same_as(fn.type) ||
            !external->first.same_as(fn.first) ||
            !dev_streq(ts.d_src + ts.d_off[external->label]+1, ts.d_len[external->label]-2,
                       ts.d_src + fn.off, fn.len) || !take(TK_IDENT) || !take(TK_LPAREN) ||
            lookup() != arg || !take(TK_IDENT) || !take(TK_RPAREN) || !take(TK_RPAREN) ||
            !take(TK_SEMI)) return false;
        if (!mark_called(*external, call)) return false;
        uint32_t bounds = (uint32_t(ts.d_val[low]) << 8) | uint32_t(ts.d_val[high]);
        if (!external->nothrow) bounds |= guard_may_throw;
        fn.inline_callee[1] = 1 + bounds;
        return true;
    }

    // Match a nonthrowing decoder with an optional record-state pointer.
    // Both calls forward input and length. The stateful path passes null
    // for its output pointer, the other passes null for the state itself.
    __device__ bool state_conversion(Symbol& fn, uint32_t globals) {
        if (fn.cxx || fn.internal || !fn.nothrow || fn.arity != 3 || count != globals+3 ||
            fn.type.kind != Kind::ULong || fn.type.is_const || fn.inner_restrict ||
            fn.first.base != Kind::Char || fn.first.pointers != 1 || fn.first.const_mask != 1 ||
            fn.first.is_const || !fn.trailing[0].same_as(fn.type) || (fn.tag_id & 4)) return false;
        Scalar state = fn.trailing[1];
        if (!state.record || state.pointers != 1 || state.const_mask || state.is_const ||
            symbols[state.record-1].role != Record) return false;
        Symbol* args = symbols+globals;
        uint32_t body = pos;
        if (!take(TK_LPAREN) || lookup() != args+2 || !take(TK_IDENT) || !take(TK_NE) ||
            !spelling("__null") || !null_pointer() || !take(TK_QUEST)) return false;
        for (unsigned arm = 0; arm < 2; ++arm) {
            uint32_t call = pos;
            Symbol* callee = lookup();
            unsigned bit = arm ? 4 : 1;
            if (!callee || callee->role != Function || callee->cxx || callee->internal ||
                callee->arity != 4-arm || !callee->nothrow || callee->prototype_only ||
                callee->array_parameter || callee->inner_restrict || callee->label ||
                (callee->tag_id & bit) || !callee->type.same_as(fn.type)) return false;
            if (!arm) {
                Scalar out = callee->first;
                if (out.pointers != 1 || out.base != Kind::WChar || out.const_mask || out.is_const ||
                    !same_parameter(callee->trailing[0], fn.first) ||
                    !callee->trailing[1].same_as(fn.type) || callee->inline_callee[1] != state.record)
                    return false;
            } else if (!same_parameter(callee->first, fn.first) ||
                       !callee->trailing[0].same_as(fn.type) ||
                       !same_parameter(callee->trailing[1], state)) return false;
            if (!take(TK_IDENT) || !take(TK_LPAREN)) return false;
            if (!arm && (!spelling("__null") || !null_pointer() || !take(TK_COMMA))) return false;
            if (lookup() != args || !take(TK_IDENT) || !take(TK_COMMA) ||
                lookup() != args+1 || !take(TK_IDENT) || !take(TK_COMMA)) return false;
            if (arm ? (!spelling("__null") || !null_pointer()) :
                      (lookup() != args+2 || !take(TK_IDENT))) return false;
            if (!take(TK_RPAREN) || (!arm && !take(TK_COLON))) return false;
            if (!mark_called(*callee, call)) return false;
            callee->tag_id |= bit << 4;
        }
        if (!take(TK_RPAREN) || pos != body+state_tokens || !take(TK_SEMI)) return false;
        fn.inline_callee[1] = body;
        fn.tag_id |= 4u << 4; // the wrapper explicitly handles a null state
        return true;
    }

    // Nonthrowing conversions forward the original input pointer and
    // a typed null output pointer. Integer conversions also pass a radix.
    // Keep the call, casts and any assembly redirect for the backend.
    __device__ bool conversion_call(Symbol& fn, uint32_t globals) {
        bool real = fn.type.kind == Kind::Float || fn.type.kind == Kind::Double;
        if (!fn.nothrow || fn.arity != 1 || count != globals+1 ||
            fn.first.pointers != 1 || fn.first.base != Kind::Char || fn.first.const_mask != 1 ||
            (!real && (fn.type.kind < Kind::Int || fn.type.kind > Kind::ULongLong))) return false;
        const bool cast = take(TK_LPAREN);
        if (cast) {
            Scalar narrowed;
            if (real || !type(narrowed) || !narrowed.same_as(fn.type) || !take(TK_RPAREN)) return false;
        }
        Symbol* target = lookup();
        if (!target || target == &fn || target->role != Function || target->cxx ||
            target->internal || !target->nothrow || target->arity != (real ? 2 : 3) || target->variadic ||
            target->prototype_only || target->records || target->array_parameter ||
            target->requires_second || target->inner_restrict || target->inline_callee[0] ||
            (!cast && !target->type.same_as(fn.type))) return false;
        if (!real && (target->type.kind < Kind::Int || target->type.kind > Kind::ULongLong ||
                      target->trailing[1].kind != Kind::Int)) return false;
        Scalar input = target->first;
        Scalar output = target->trailing[0];
        // __restrict on the parameter itself does not change its type.
        input.restricted = output.restricted = false;
        if (!input.same_as(fn.first) || output.base != Kind::Char || output.pointers != 2 ||
            !mark_called(*target, pos)) return false;
        ++pos;
        if (!take(TK_LPAREN) || lookup() != symbols+globals || !take(TK_IDENT) ||
            !take(TK_COMMA) || !take(TK_LPAREN)) return false;
        Scalar pointer;
        if (!type(pointer) || !pointer.same_as(output) || !take(TK_RPAREN)) return false;
        if (!null_pointer()) return false;
        if (!real && (!take(TK_COMMA) || !integer() || ts.d_len[pos-1] > 10 ||
                      ts.d_val[pos-1] > 0x7fffffffu ||
                      (ts.d_flags[pos-1] & (TF_UNSIGNED | TF_LONG | TF_LLONG)))) return false;
        if (!take(TK_RPAREN) || !take(TK_SEMI)) return false;
        target->null_forwarded = true;
        return true;
    }

    // These builtins have an external libc implementation with the same
    // signature. Require a matching asm declaration, including its exact
    // spelling, so lowering cannot invent an implicit external function.
    __device__ bool search_builtin(const Symbol& fn) const {
        const char* id = ts.d_src + ts.d_off[pos];
        unsigned n = ts.d_len[pos];
        if (n <= 10 || !dev_streq(id+10, n-10, ts.d_src+ts.d_off[fn.label]+1,
                                 ts.d_len[fn.label]-2)) return false;
        if (spelling("__builtin_memchr"))
            return fn.type.base == Kind::Void && fn.arity == 3 &&
                   fn.trailing[0].kind == Kind::Int && fn.trailing[1].kind == Kind::ULong;
        if (fn.type.base != Kind::Char || fn.arity != 2) return false;
        if (spelling("__builtin_strchr") || spelling("__builtin_strrchr") ||
            spelling("__builtin_index") || spelling("__builtin_rindex"))
            return fn.trailing[0].kind == Kind::Int;
        return (spelling("__builtin_strstr") || spelling("__builtin_strpbrk")) &&
               fn.trailing[0].pointers == 1 && fn.trailing[0].base == Kind::Char &&
               fn.trailing[0].const_mask == 1;
    }

    // A GNU extern inline definition supplies a body for substitution,
    // separate from the external declaration. Preserve it as an inline-only
    // function in the declaration pass. For direct forwarding, substituting
    // the body changes only the call target, preserving argument evaluation.
    __device__ bool inline_forwarder(Symbol& fn, uint32_t name, Scalar result,
                                     const a64_mangle::Type* params, uint32_t globals) {
        bool constant = result.const_mask != 0;
        if (fn.called || fn.inline_callee[constant] || count - globals != fn.arity ||
            !take(TK_LBRACE) || !take(TK_RETURN) || kind() != TK_IDENT) return false;
        uint32_t callee = pos;
        Symbol* target = lookup();
        if (target) {
            if (target == &fn || !target->alternate || target->arity != fn.arity ||
                target->type.base != result.base || (fn.nothrow && !target->nothrow)) return false;
            for (unsigned i = 1; i < fn.arity; ++i)
                if (!target->trailing[i-1].same_as(fn.trailing[i-1])) return false;
            if (!mark_called(*target, callee)) return false;
        } else {
            if (!search_builtin(fn)) return false;
            target = &fn;
        }
        ++pos;
        if (!take(TK_LPAREN)) return false;
        for (unsigned i = 0; i < fn.arity; ++i) {
            if (i && !take(TK_COMMA)) return false;
            if (lookup() != symbols + globals + i) return false;
            ++pos;
        }
        if (!take(TK_RPAREN) || !take(TK_SEMI) || !take(TK_RBRACE)) return false;
        use_name(callee, overload_target(*target, constant));
        fn.inline_callee[constant] = callee;
        Symbol local = fn;
        local.internal = true;
        return mangle(local, name, name, params);
    }

    // Rotate declarations and retain integer arguments in attributes.
    // The caller updates any symbol whose canonical name moved.
    __device__ void reverse_header(uint32_t begin, uint32_t end) {
        while (begin < end && begin < --end) {
            uint8_t k = ts.d_kind[begin];
            uint16_t flags = ts.d_flags[begin];
            uint32_t off = ts.d_off[begin], len = ts.d_len[begin];
            uint64_t val = (k == TK_IDENT || k == TK_INT) ? ts.d_val[begin] : 0;
            ts.d_kind[begin] = ts.d_kind[end];
            ts.d_flags[begin] = ts.d_flags[end];
            ts.d_off[begin] = ts.d_off[end];
            ts.d_len[begin] = ts.d_len[end];
            ts.d_val[begin] = (ts.d_kind[end] == TK_IDENT || ts.d_kind[end] == TK_INT) ? ts.d_val[end] : 0;
            ts.d_kind[end] = k;
            ts.d_flags[end] = flags;
            ts.d_off[end] = off;
            ts.d_len[end] = len;
            ts.d_val[end] = val;
            ++begin;
        }
    }

    __device__ bool terminal_attributes(bool& always) {
        bool noreturn = false, cold = false;
        always = false;
        while (take(TK_ATTRIBUTE)) {
            if (!take(TK_LPAREN) || !take(TK_LPAREN)) return false;
            do {
                if (!noreturn && spelling("__noreturn__")) noreturn = true;
                else if (!always && spelling("__always_inline__")) always = true;
                else if (!cold && spelling("__cold__")) cold = true;
                else return false;
                ++pos;
            } while (take(TK_COMMA));
            if (!take(TK_RPAREN) || !take(TK_RPAREN)) return false;
        }
        return noreturn;
    }

    __device__ bool terminal_signature(Role role) {
        Scalar result{};
        result.kind = Kind::Void;
        if (!take(TK_VOID) || (!scope_id && spelling("main")) || !add(role, result) ||
            !take(TK_LPAREN) || !take(TK_RPAREN) || !spelling("noexcept") || !take(TK_IDENT)) return false;
        ts.d_kind[pos-1] = TK_EXTENSION;
        Symbol& fn = symbols[count-1];
        fn.cxx = fn.nothrow = true;
        fn.internal = role == Definition;
        fn.visibility = visibility;
        return mangle(fn, fn.name, fn.name, nullptr);
    }

    // A direct, argument-free, always-inline tail call has no conversions
    // or cleanup. Both functions must be noreturn and noexcept so forwarding
    // the checked call cannot bypass an exception boundary.
    __device__ bool terminal_forwarder(uint32_t start) {
        if (!take(TK_INLINE) || !terminal_signature(Definition) || !take(TK_LBRACE)) return false;
        Symbol& fn = symbols[count-1];
        const uint32_t prototype = pos;
        bool always;
        if (!terminal_signature(BlockFunction) || !terminal_attributes(always) || always || !take(TK_SEMI))
            return false;
        Symbol& target = symbols[count-1];
        const uint32_t call = pos;
        if (lookup_in(scope_id) != &target || !take(TK_IDENT) || !take(TK_LPAREN) ||
            !take(TK_RPAREN) || !take(TK_SEMI) || !take(TK_RBRACE)) return false;
        ts.d_kind[start] = TK_STATIC;
        mark_visibility(prototype, visibility);
        use_name(call, target.name);
        // Move the block prototype to file scope for the backend only.
        reverse_header(start, prototype);
        reverse_header(prototype, call);
        reverse_header(start, call);
        target.name -= prototype - start;
        fn.name += call - prototype;
        fn.inline_callee[0] = target.name;
        return true;
    }

    // TK_INT128 also covers __uint128_t. Only admit the explicit signed
    // spelling in the checked unary signatures below.
    __device__ bool signed128(Scalar& t) {
        if (!spelling("__int128") || !take(TK_INT128)) return false;
        t = {};
        t.kind = Kind::Int128;
        return true;
    }

    // Keep the original conditional for the wide integer backend. All
    // three reads must bind to the same nonvolatile parameter.
    __device__ bool int128_abs(const Symbol* arg) {
        return lookup() == arg && take(TK_IDENT) && take(TK_GE) && spelling("0") &&
               take(TK_INT) && take(TK_QUEST) && lookup() == arg && take(TK_IDENT) &&
               take(TK_COLON) && take(TK_MINUS) && lookup() == arg && take(TK_IDENT) &&
               take(TK_SEMI) && take(TK_RBRACE);
    }

    // Keep generic C++ conversions and arithmetic out of wide wrappers.
    __device__ bool wide_unary_body(const Symbol& fn, uint32_t globals) {
        if (fn.role == Definition || fn.arity != 1 || fn.variadic || fn.array_parameter ||
            fn.type.is_const || !fn.first.same_as(fn.type) || count != globals+1 ||
            !take(TK_LBRACE) || !take(TK_RETURN)) return false;
        const bool integral = fn.type.kind == Kind::Int128;
        if (integral && lookup() == symbols+globals) return int128_abs(symbols+globals);
        const uint32_t start = pos;
        Symbol* callee = resolve();
        uint32_t name = pos;
        if (callee ? callee->role != UnaryOverload : (integral || pos != start || !spelling("__builtin_fabsl")))
            return false;
        if (!take(TK_IDENT) || !take(TK_LPAREN) || lookup() != symbols+globals) return false;
        if (callee) {
            if (!unary_call(callee, name, fn.type)) return false;
        } else if (!take(TK_IDENT) || !take(TK_RPAREN) || !take(TK_SEMI)) return false;
        return take(TK_RBRACE);
    }

    // Accept only a pair of identical integer fields returned by value.
    // Record identity survives typedefs and namespace using-declarations.
    __device__ bool pair_type(const Scalar& t, const Scalar& component) const {
        if (!t.by_value() || t.is_const || t.record > count) return false;
        const Symbol& record = symbols[t.record-1];
        return record.role == Record && record.first.kind != Kind::Invalid &&
               component.same_as(record.first);
    }

    __device__ bool pair_target(const Symbol& fn) const {
        return fn.role == Function && !fn.cxx && !fn.internal && !fn.label && !fn.no_return &&
               !fn.variadic && !fn.array_parameter && !fn.callback_parameter && fn.arity == 2 &&
               fn.first.same_as(fn.trailing[0]) && pair_type(fn.type, fn.first);
    }

    // A namespace import introduces an additional overload without
    // modifying the candidate set or ABI identity in the source namespace.
    __device__ Symbol* pair_candidate(Symbol* item) {
        if (item->role == PairImport) return symbols + (item->label-1);
        if (item->role == PairOverload) return item;
        if (item->role != FunctionImport) return nullptr;
        Symbol* target = imported(item);
        return target && pair_target(*target) ? target : nullptr;
    }

    // Keep the actual local, signed arithmetic and field stores in the
    // backend. Verify that both fields are initialized exactly once and
    // that the original arguments are the operands in both expressions.
    __device__ bool pair_arithmetic(const Symbol& fn, uint32_t globals) {
        Scalar result;
        if (!take(TK_LBRACE) || !type(result, true) || !result.same_as(fn.type) ||
            !add(Value, result) || !take(TK_SEMI)) return false;
        const Symbol& record = symbols[result.record-1];
        Symbol* local = symbols + globals+2;
        for (unsigned i=0; i<2; ++i) {
            if (lookup() != local || !take(TK_IDENT) || !take(TK_DOT) ||
                kind() != TK_IDENT || !same(pos, record.inline_callee[i])) return false;
            ++pos;
            if (!take(TK_ASSIGN) || lookup() != symbols+globals || !take(TK_IDENT) ||
                !take(i ? TK_PERCENT : TK_SLASH) || lookup() != symbols+globals+1 ||
                !take(TK_IDENT) || !take(TK_SEMI)) return false;
        }
        if (!take(TK_RETURN) || lookup() != local || !take(TK_IDENT) ||
            !take(TK_SEMI) || !take(TK_RBRACE)) return false;
        pop_symbols(globals);
        return true;
    }

    // The complete return statement must pass the two original parameters
    // in order. Do not use return type to choose an overload.
    __device__ bool pair_body(Symbol& fn, uint32_t globals) {
        if (count != globals+2 || !take(TK_LBRACE) || !take(TK_RETURN)) return false;
        Symbol* target = resolve();
        if (!target || target == &fn) return false;
        if (!fn.cxx) {
            for (Symbol* item = target;; item = symbols + (item->start-1)) {
                target = pair_candidate(item);
                if (!target) return false;
                if (fn.first.same_as(target->first)) break;
                if (item->role == FunctionImport || !item->start) return false;
            }
        } else if (!pair_target(*target)) return false;
        if (!target->first.same_as(fn.first) || !target->type.same_as(fn.type) ||
            (fn.nothrow && !target->nothrow)) return false;
        const uint32_t callee = pos;
        if (!take(TK_IDENT) || !take(TK_LPAREN) || lookup() != symbols+globals ||
            !take(TK_IDENT) || !take(TK_COMMA) || lookup() != symbols+globals+1 ||
            !take(TK_IDENT) || !take(TK_RPAREN) || !take(TK_SEMI) || !take(TK_RBRACE)) return false;
        if (!mark_called(*target, callee)) return false;
        if (target->cxx) use_name(callee, target->name);
        pop_symbols(globals);
        return true;
    }

    // Retain the inline body under its own private ABI name. The optional
    // imported C overload must have a different exact parameter type.
    __device__ bool pair_inline() {
        ts.d_kind[pos++] = TK_STATIC;
        Scalar result;
        if (!type(result, true) || !result.by_value()) return false;
        Symbol* prior = lookup_in(scope_id);
        if (prior && prior->role != FunctionImport) return false;
        if (!add(PairOverload, result, prior) || !take(TK_LPAREN)) return false;
        Symbol& fn = symbols[count-1];
        fn.cxx = fn.internal = true;
        fn.arity = 2;
        uint32_t globals = count;
        a64_mangle::Type sig[2]{};
        for (unsigned i=0; i<2; ++i) {
            Scalar& param = i ? fn.trailing[0] : fn.first;
            if ((i && !take(TK_COMMA)) || !type(param) || !pair_type(result, param) ||
                !param.signature(sig[i]) || !add(Value, param)) return false;
        }
        if (prior) {
            Symbol* other = imported(prior);
            if (!other || !pair_target(*other) || other->first.same_as(fn.first)) return false;
        }
        if (!take(TK_RPAREN) || !mangle(fn, fn.name, fn.name, sig)) return false;
        if (kind() == TK_LBRACE) return pair_arithmetic(fn, globals);
        if (!spelling("noexcept") || !take(TK_IDENT)) return false;
        ts.d_kind[pos-1] = TK_EXTENSION;
        fn.nothrow = true;
        return pair_body(fn, globals);
    }

    enum Linkage { Inherit, C, Cxx };
    // An explicit extern or a single linkage declaration can declare
    // external storage. A bare object in a C linkage block defines it.
    // Keep array element types separate from scalar pointers, including
    // on compatible redeclarations with a different bound expression.
    __device__ bool object_declaration(Scalar type, uint32_t start, Linkage linkage,
                                       bool single, bool external) {
        const bool array = ts.d_kind[pos+1] == TK_LBRACK;
        const bool declaration = (single || external) && ts.d_kind[pos+1] != TK_ASSIGN;
        if ((!single && linkage != C && !external) || type.kind == Kind::Void ||
            type.kind == Kind::NullPtr || type.kind == Kind::Named || type.by_value() ||
            (!declaration && (type.is_const || array)) || (array && type.restricted) ||
            spelling("main")) return false;
        Role role = array ? ExternalArray : Value;
        Symbol* prior = lookup_in(0);
        if (prior) {
            if (!declaration || prior->role != role || !prior->start || !prior->type.same_as(type) ||
                (linkage != Inherit && prior->cxx != (linkage == Cxx)) ||
                (prior->visibility && visibility && prior->visibility != visibility)) return false;
            ++pos;
        } else if (!add(role, type)) return false;
        Symbol& obj = prior ? *prior : symbols[count-1];
        if (!prior) {
            obj.cxx = linkage != C;
            obj.start = declaration ? start : 0;
        }
        if (visibility) obj.visibility = visibility;
        mark_visibility(start, obj.visibility);
        if (array) {
            unsigned bound;
            if (!take(TK_LBRACK) || !field_bound(&bound) || (prior && bound != obj.label)) return false;
            obj.label = bound;
        }
        if (declaration) {
            if (single) ts.d_kind[start-1] = TK_EXTERN;
        } else if (take(TK_ASSIGN)) {
            if (!integer() || (type.pointers && (ts.d_len[pos-1] > 16 || ts.d_val[pos-1]))) return false;
        }
        return take(TK_SEMI);
    }

    __device__ bool declaration(bool single, Linkage linkage, bool external, bool internal,
                                bool terminal = false) {
        bool inlined = external && take(TK_INLINE);
        bool always = false;
        if (inlined && !inline_attributes(always)) return false;
        uint32_t start = pos;
        Scalar result;
        const bool wide_integer = kind() == TK_INT128;
        if (wide_integer) {
            if (inlined || !signed128(result)) return false;
        } else if (kind() == TK_ENUM) {
            if (linkage != C || !enum_type(result)) return false;
        } else if (!type(result, linkage == C, true)) return false;
        bool layout_only = wide_integer || result.layout_only();
        uint32_t type_end = pos;
        bool leaf = inlined && !always && take(TK_ATTRIBUTE);
        if (leaf && (!take(TK_LPAREN) || !take(TK_LPAREN) || !spelling("__leaf__") ||
                     !take(TK_IDENT) || !take(TK_RPAREN) || !take(TK_RPAREN))) return false;
        if (kind() != TK_IDENT || (terminal && result.kind != Kind::Void)) return false;
        if (pos + 1 < ts.total_tokens && ts.d_kind[pos+1] != TK_LPAREN) {
            if (layout_only || scope_id || inlined || internal || terminal) return false;
            return object_declaration(result, start, linkage, single, external);
        }
        const bool returns_void = result.kind == Kind::Void;
        const bool entry = !scope_id && spelling("main");
        const uint32_t name = pos;
        Symbol* prior = lookup_in(scope_id);
        if (prior) {
            if (wide_integer || terminal || prior->nonempty || (prior->callback_parameter && (!inlined || prior->cxx)) ||
                prior->first.kind == Kind::Named || result.kind == Kind::Named ||
                (prior->role != Function && prior->role != Definition)) return false;
            if (prior->cxx && prior->inline_callee[0] && !prior->alternate) return false;
            if (linkage != Inherit && (linkage == Cxx) != prior->cxx) return false;
            if (internal && !prior->internal) return false;
            ++pos;
        } else if (!add(Function, result)) return false;
        Symbol& fn = prior ? *prior : symbols[count-1];
        if (!prior) {
            fn.cxx = linkage != C;
            fn.internal = internal;
        }
        if (inlined && (fn.cxx ? !always || !fn.alternate :
                        always || !prior || fn.called || fn.inline_callee[0] || fn.label)) return false;
        if (inlined && visibility && fn.visibility != visibility) return false;
        if (!inlined && !fn.internal) {
            if (fn.visibility && visibility && fn.visibility != visibility) return false;
            if (visibility) fn.visibility = visibility;
            mark_visibility(start, fn.visibility);
        }
        if (entry && (!fn.cxx || fn.internal || result.kind != Kind::Int || result.is_const || result.volatile_base)) return false;
        if (fn.cxx && (result.restricted ||
                       (result.pointers && result.base == Kind::Invalid))) return false;
        uint32_t globals = count;
        // C wrappers may have pointer types. Keep exact token matching for
        // those signatures, including C linkage inherited by a definition.
        uint32_t prev = fn.start;
        if (prior && !fn.cxx) {
            for (uint32_t i = start; i < type_end; ++i)
                if (!same(prev++, i)) return false;
            if (!same(prev++, name) || ts.d_kind[prev++] != TK_LPAREN) return false;
        }
        if (!take(TK_LPAREN)) return false;
        if (result.kind == Kind::Named || kind() == TK_ENUM) {
            if (fn.cxx || prior || inlined || terminal || scope_id || layout_only) return false;
            return enum_switch(fn, globals);
        }
        a64_mangle::Type params[max_params];
        Scalar first{};
        bool array_parameter = false, variadic = false;
        uint64_t strings = 0, integral = 0, pointers = 0;
        unsigned arity = 0;
        if (result.by_value()) fn.prototype_only = true;
        if (kind() != TK_RPAREN) {
            do {
                if (take(TK_ELLIPSIS)) {
                    if (fn.cxx || !arity) return false;
                    variadic = true;
                    break;
                }
                uint32_t arg = pos;
                Scalar t;
                Symbol* alias = nullptr;
                if (wide_integer) {
                    if (arity || !signed128(t) || kind() != TK_IDENT) return false;
                } else if (!type(t, !fn.cxx, true, &alias, TypeUse::Parameter) ||
                           (!fn.cxx && t.bfloat())) return false;
                if (alias || kind() == TK_LPAREN) {
                    if (scope_id || arity == max_params) return false;
                    if (inlined || prior) {
                        if (!inlined || !prior || !fn.callback_parameter || fn.cxx || !alias ||
                            arity+1 != fn.arity || !same(prev++, arg)) return false;
                        if (ts.d_kind[prev] == TK_IDENT) ++prev;
                        if (ts.d_kind[prev] != TK_RPAREN) return false;
                    }
                    if (alias) {
                        if (kind() == TK_IDENT) {
                            if (!add(Callback)) return false;
                            symbols[count-1].start = alias->start;
                        }
                    } else if (!callback_pointer(t, false)) return false;
                    fn.callback_parameter = fn.prototype_only = true;
                    ++arity;
                    continue;
                }
                if (t.layout_only()) layout_only = true;
                if (t.restricted) {
                    if (ts.d_kind[pos-1] != TK_RESTRICT) fn.inner_restrict = true;
                    for (uint32_t i = arg; i+1 < pos; ++i)
                        if (ts.d_kind[i] == TK_RESTRICT) fn.inner_restrict = true;
                }
                if (!arity && pos == arg + 1 && ts.d_kind[arg] == TK_VOID && kind() == TK_RPAREN) break;
                if (arity == max_params || t.kind == Kind::Void) return false;
                if (t.kind == Kind::NullPtr && (arity || kind() == TK_COMMA)) return false;
                // Adjust only the outer array parameter. Leave its tokens
                // intact for the C declaration pass, which also performs
                // array decay. The ABI and attributes see the pointer type.
                bool array = starts_array_parameter();
                if (array && ((!fn.cxx && prior) || t.restricted || t.kind == Kind::NullPtr ||
                              !t.pointer_to())) return false;
                // An untagged opaque typedef denotes a function type.
                // Only pointers to objects qualify for access attributes.
                if (t.pointers && !(t.pointers == 1 && t.record && symbols[t.record-1].role == Opaque &&
                                    !symbols[t.record-1].tag_id)) pointers |= 1ull << arity;
                if (t.pointers == 1 && t.base == Kind::Char) strings |= 1ull << arity;
                if (!arity) {
                    fn.takes_pointer = t.pointers != 0;
                    fn.first = first = t;
                } else if (!prior && arity <= 2) fn.trailing[arity-1] = t;
                else if (!fn.cxx && arity == 3 && t.pointers == 1 && t.record &&
                         !t.const_mask && !t.is_const) fn.inline_callee[1] = t.record;
                if (t.by_value()) fn.records = true;
                if (fn.cxx) {
                    if (!t.signature(params[arity])) return false;
                } else if (prior) {
                    if (arity >= fn.arity) return false;
                    // GNU restrict on the parameter itself is not part of
                    // the function type. Keep inner pointer layers exact.
                    uint32_t end = pos - (ts.d_kind[pos-1] == TK_RESTRICT);
                    for (uint32_t i = arg; i < end; ++i)
                        if (!same(prev++, i)) return false;
                    if (ts.d_kind[prev] == TK_RESTRICT) ++prev;
                    if (ts.d_kind[prev] == TK_IDENT) ++prev;
                    if (ts.d_kind[prev++] != (arity+1 < fn.arity || fn.variadic ? TK_COMMA : TK_RPAREN))
                        return false;
                }
                if (kind() == TK_IDENT && !add(Value, t)) return false;
                if (array) {
                    ++pos;
                    bool unsized = take(TK_RBRACK);
                    if (!unsized && !field_bound()) return false;
                    if (!fn.cxx && (unsized || t.pointers > 1 || t.record || t.direct_tag))
                        fn.prototype_only = true;
                    fn.array_parameter = array_parameter = true;
                } else if (t.kind >= Kind::Bool && t.kind <= Kind::ULongLong) {
                    integral |= 1ull << arity;
                }
                ++arity;
            } while (take(TK_COMMA));
        }
        if (!take(TK_RPAREN) || (prior && (arity != fn.arity || variadic != fn.variadic)) ||
            (entry && arity)) return false;
        fn.variadic = variadic;
        if (first.kind == Kind::NullPtr && arity != 1) return false;
        if (variadic || (fn.records && (arity > 3 || array_parameter))) fn.prototype_only = true;
        if (!inlined) fn.start = start;
        fn.arity = arity;
        bool different = fn.cxx && !result.same_as(fn.type);
        if (!prototype_suffix(fn, prior != nullptr, different, entry, inlined, strings, integral, pointers))
            return false;
        // A shared asm-label overload pair has only one Symbol. Never
        // transfer a deprecation between its two different declarations.
        if (fn.deprecated && (different || fn.alternate)) return false;
        if (fn.no_return && kind() != TK_SEMI) return false;
        if (fn.cxx && fn.array_parameter && (different || fn.alternate || inlined)) return false;
        if (result.by_value() && kind() == TK_LBRACE) {
            if (prior || scope_id || inlined || terminal || !pair_target(fn) ||
                !pair_body(fn, globals)) return false;
            fn.role = Definition;
            return true;
        }
        if (terminal && (!fn.nothrow || fn.label || kind() != TK_SEMI)) return false;
        if (layout_only && ((!fn.cxx && result.bfloat()) || fn.label || inlined)) return false;
        if (fn.callback_parameter) {
            // Without a function-type mangler a C++ prototype requires an
            // explicit assembler name. Keep it unavailable to direct calls.
            if ((fn.cxx && !fn.label) || layout_only) return false;
            if (kind() != TK_SEMI) {
                if (fn.cxx || fn.label || fn.variadic || fn.nothrow || leaf || fn.records ||
                    fn.array_parameter || fn.role == Definition || !take(TK_LBRACE) ||
                    (inlined && !c_inline_body(fn, name))) return false;
                if (returns_void) {
                    if (inlined || !callback_forward(fn, globals)) return false;
                } else if (fn.arity == 2 || fn.arity == 3) {
                    if (inlined || !worker_body(fn, globals)) return false;
                } else if (!comparison_body(fn, globals)) return false;
                fn.role = Definition;
                pop_symbols(globals);
                return true;
            }
        } else if (fn.cxx && !entry && !qualify_overload(fn, name, result, first, params)) return false;
        if (layout_only) {
            // Keep extended signatures unavailable to generic calls.
            fn.prototype_only = true;
            if (wide_integer || (kind() != TK_SEMI && result.kind == Kind::LongDouble)) {
                if (!wide_unary_body(fn, globals)) return false;
                fn.role = Definition;
            } else if (!take(TK_SEMI)) {
                // Only compare two pointers of the same base type.
                if (!fn.cxx || fn.role == Definition || result.layout_only() ||
                    arity != 2 || count != globals+2 ||
                    (result.kind != Kind::Int && result.kind != Kind::Bool) ||
                    !take(TK_LBRACE) || !take(TK_RETURN)) return false;
                for (unsigned i = 0; i < 2; ++i) {
                    const Scalar& param = symbols[globals+i].type;
                    if (param.pointers != 1 || !param.layout_only() || param.base != first.base ||
                        param.volatile_base != first.volatile_base) return false;
                    if (i && !take(TK_EQ) && !take(TK_NE)) return false;
                    Symbol* operand = lookup();
                    if (!operand || operand < symbols + globals || !take(TK_IDENT)) return false;
                }
                if (!take(TK_SEMI) || !take(TK_RBRACE)) return false;
                fn.role = Definition;
            }
        } else if (inlined && fn.cxx) {
            if (!inline_forwarder(fn, name, result, params, globals)) return false;
        } else if (!take(TK_SEMI)) {
            if (fn.prototype_only || (!fn.cxx && array_parameter) || fn.label ||
                fn.role == Definition || !take(TK_LBRACE)) return false;
            if (inlined && !c_inline_body(fn, name)) return false;
            // Record the operator only for an exact two-parameter GNU
            // inline equality body. The normal expression checks still run.
            if (inlined && fn.arity == 2 && fn.type.kind == Kind::Int && inline_word(fn.first) &&
                fn.first.same_as(fn.trailing[0]) && count == globals+2 && pos+5 < ts.total_tokens &&
                kind() == TK_RETURN && same(pos+1, symbols[globals].name) && ts.d_kind[pos+2] == TK_EQ &&
                same(pos+3, symbols[globals+1].name) && ts.d_kind[pos+4] == TK_SEMI &&
                ts.d_kind[pos+5] == TK_RBRACE) fn.inline_callee[1] = pos+2;
            bool no_calls = inlined && (leaf || fn.nothrow);
            if (no_calls && kind() != TK_RETURN) return false;
            fn.role = Definition;
            bool returned = false;
            while (kind() != TK_RBRACE) {
                if (take(TK_RETURN)) {
                    if (returns_void) {
                        if (!take(TK_SEMI) && !expression(ReturnVoid, {}, no_calls)) return false;
                    } else if (no_calls && leaf && fn.arity == 3 && kind() == TK_LPAREN &&
                               pos+3 < ts.total_tokens && ts.d_kind[pos+2] == TK_NE &&
                               ts.d_kind[pos+3] == TK_IDENT &&
                               dev_streq_cstr(ts.d_src + ts.d_off[pos+3], ts.d_len[pos+3], "__null")) {
                        if (!state_conversion(fn, globals)) return false;
                    } else if (no_calls && leaf && kind() == TK_LPAREN && pos+1 < ts.total_tokens &&
                               ts.d_kind[pos+1] == TK_BUILTIN_CONSTANT_P) {
                        if (!guarded_conversion(fn, globals)) return false;
                    } else if (no_calls && pos+1 < ts.total_tokens &&
                               ((kind() == TK_IDENT && ts.d_kind[pos+1] == TK_LPAREN && lookup()) ||
                                (kind() == TK_LPAREN && ts.d_kind[pos+1] == TK_INT_KW))) {
                        if (!conversion_call(fn, globals)) return false;
                    } else if (!expression(NeedValue, result, no_calls)) return false;
                    returned = true;
                    break;
                }
                if (kind() == TK_WHILE) {
                    if (no_calls || !range_loop(globals, fn)) return false;
                    continue;
                }
                if (kind() == TK_FOR) {
                    if (no_calls || !bit_loop(globals, fn)) return false;
                    continue;
                }
                if (kind() == TK_IF && !returns_void) {
                    if (no_calls || !word_branches(globals, fn)) return false;
                    returned = true;
                    break;
                }
                if (kind() == TK_IF && returns_void) {
                    if (no_calls || !mask_guard(globals, fn)) return false;
                    continue;
                }
                if (kind() == TK_STAR) {
                    if (no_calls || !mask_update()) return false;
                    continue;
                }
                bool named_cast = kind() == TK_IDENT && spelling("static_cast");
                if (named_cast || (kind() == TK_LPAREN && pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_VOID)) {
                    if (no_calls || !explicit_conversion_discard(named_cast)) return false;
                    continue;
                }
                // Explicit discard of an integer constant. Keep the
                // expression in the body and lower only the cast syntax.
                if (take(TK_LPAREN)) {
                    uint32_t cast = pos;
                    if (!spelling("static_cast") || !take(TK_IDENT) || !take(TK_LT) ||
                        !take(TK_VOID) || !take(TK_GT) || !take(TK_LPAREN) || !integer() ||
                        !take(TK_RPAREN) || !take(TK_RPAREN) || !take(TK_SEMI)) return false;
                    ts.d_kind[cast] = TK_EXTENSION;
                    ts.d_kind[cast+1] = TK_LPAREN;
                    ts.d_kind[cast+3] = TK_RPAREN;
                    continue;
                }
                Symbol* s = lookup();
                bool scoped_call = s && s->role == Namespace && pos+4 < ts.total_tokens &&
                                   (ts.d_kind[pos+4] == TK_LPAREN || ts.d_kind[pos+4] == TK_LT);
                Symbol* local_type = s;
                if (s && s->role == Namespace && pos+4 < ts.total_tokens && ts.d_kind[pos+4] == TK_IDENT) {
                    pos += 3;
                    local_type = lookup_in(uint16_t(s - symbols + 1));
                    pos -= 3;
                }
                if (local_type && local_type->role == OffsetAlias) {
                    if (no_calls || !offset_body(*local_type, result)) return false;
                    returned = true;
                    break;
                }
                if (local_type && local_type->role == ScopedEnum) {
                    if (no_calls || result.kind != Kind::UInt || !enum_local()) return false;
                    returned = true;
                    break;
                }
                if (s && (scoped_call || s->role == Function || s->role == Definition ||
                          s->role == Callback || s->role == EnumConversion || s->role == InlineRedirect)) {
                    if (!expression(Discard)) return false;
                } else if (s && s->role == ThreadValue) {
                    ++pos;
                    if (!take(TK_ASSIGN) || !expression(NeedValue, s->type)) return false;
                } else if (!local(globals, fn, returned)) return false;
                else if (returned) break;
            }
            if ((!returns_void && !returned) || (inlined && fn.called) || !take(TK_RBRACE)) return false;
        }
        pop_symbols(globals);
        return true;
    }

    // Retain the attribute for the declaration pass, accepting only a
    // restatement of the AAPCS64 alignment used by layout queries.
    __device__ bool natural_alignment(Scalar type) {
        uint32_t name = pos;
        if (!take(TK_IDENT) || !take(TK_ATTRIBUTE) || !take(TK_LPAREN) || !take(TK_LPAREN) ||
            (!spelling("aligned") && !spelling("__aligned__")) || !take(TK_IDENT) ||
            !take(TK_LPAREN) || !integer() || ts.d_len[pos-1] > 16 ||
            ts.d_val[pos-1] != scalar_layout(type) || !take(TK_RPAREN) || !take(TK_RPAREN) ||
            !take(TK_RPAREN) || kind() != TK_SEMI) return false;
        return move_typedef_attribute(name);
    }

    // The declaration pass reads attributes in the type specifiers.
    __device__ bool move_typedef_attribute(uint32_t name) {
        reverse_header(name+1, pos);
        reverse_header(name, pos);
        --pos;
        return true;
    }

    // Mode attributes on an integer typedef select a canonical integer
    // type. In AArch64 LP64, word and DI both denote long, not long long.
    __device__ bool integer_mode(uint32_t start, Scalar& type) {
        const bool uns = type.kind == Kind::UInt;
        if ((!uns && type.kind != Kind::Int) || type.is_const || kind() != TK_IDENT) return false;
        for (uint32_t i = start; i < pos; ++i) {
            uint8_t k = ts.d_kind[i];
            if (k != TK_INT_KW && k != TK_SIGNED && k != TK_UNSIGNED) return false;
        }
        uint32_t name = pos++;
        if (!take(TK_ATTRIBUTE) || !take(TK_LPAREN) || !take(TK_LPAREN) ||
            (!spelling("__mode__") && !spelling("mode")) || !take(TK_IDENT) ||
            !take(TK_LPAREN) || kind() != TK_IDENT) return false;
        if (spelling("word") || spelling("__word__") || spelling("DI") || spelling("__DI__"))
            type.kind = uns ? Kind::ULong : Kind::Long;
        else if (spelling("QI") || spelling("__QI__")) type.kind = uns ? Kind::UChar : Kind::SChar;
        else if (spelling("HI") || spelling("__HI__")) type.kind = uns ? Kind::UShort : Kind::Short;
        else if (!spelling("SI") && !spelling("__SI__")) return false;
        ++pos;
        if (!take(TK_RPAREN) || !take(TK_RPAREN) || !take(TK_RPAREN) || kind() != TK_SEMI)
            return false;
        return move_typedef_attribute(name);
    }

    // A C compatibility header can re-export a namespace member that
    // came from global scope. Reuse an identical declaration. If overloads
    // were added in the namespace, retain the exact chain visible here.
    __device__ bool global_using() {
        uint32_t start = pos++;
        if (take(TK_COLON) && (!take(TK_COLON) || ts.d_off[pos-2]+1 != ts.d_off[pos-1]))
            return false;
        Symbol* space = lookup_in(0);
        if (!space || space->role != Namespace || !take(TK_IDENT) || !take(TK_COLON) ||
            !take(TK_COLON) || ts.d_off[pos-2]+1 != ts.d_off[pos-1]) return false;
        Symbol* source = lookup_in(uint16_t(space - symbols + 1));
        Symbol* prior = lookup_in(0);
        if (!source || !prior || spelling("main")) return false;
        if (source->role == FunctionImport) {
            if (imported(source) != prior) return false;
            ++pos;
        } else if (source->role == Alias || source->role == Record || source->role == Opaque) {
            if (source->role != prior->role || !source->type.same_as(prior->type) ||
                (source->role == Opaque && !source->type.record) ||
                (source->type.pointers && source->type.base == Kind::Invalid && !source->type.record))
                return false;
            ++pos;
        } else if (source->role == UnaryOverload || source->role == PairOverload ||
                   source->role == PairImport) {
            if (prior->role == FunctionImport) {
                if (imported(prior) != source) return false;
                ++pos;
            } else {
                Symbol* root = source;
                while (root->role == UnaryOverload || root->role == PairOverload ||
                       root->role == PairImport) {
                    if (!root->start) return false;
                    root = symbols + (root->start-1);
                }
                if (root->role != FunctionImport || imported(root) != prior ||
                    !add(FunctionImport, {}, prior)) return false;
                Symbol& binding = symbols[count-1];
                binding.start = uint32_t(source - symbols);
                binding.alternate = source->alternate;
            }
        } else return false;
        if (!take(TK_SEMI)) return false;
        for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_SEMI;
        return true;
    }

    __device__ bool using_declaration() {
        uint32_t start = pos++;
        bool absolute = take(TK_COLON);
        if (absolute && (!take(TK_COLON) || ts.d_off[start+1]+1 != ts.d_off[start+2])) return false;
        // A relative qualifier must resolve in the current scope first.
        // Only an explicit leading :: can bypass a shadowing declaration.
        Symbol* source = absolute ? lookup_in(0) : lookup();
        if (!source || (!absolute && source->role != Namespace)) return false;
        bool same_scope = false;
        if (source->role == Namespace) {
            uint16_t scope = uint16_t(source - symbols + 1);
            ++pos;
            if (!take(TK_COLON) || !take(TK_COLON) || ts.d_off[pos-2]+1 != ts.d_off[pos-1])
                return false;
            // Resolve the original declaration, including its overload
            // snapshot, even when reopening the declaring namespace.
            source = imported(lookup_in(scope));
            if (!source) return false;
            same_scope = scope == scope_id;
        }
        if (source->role == PairOverload) {
            // Only a single candidate may be added. Reject all signature
            // collisions, including those with an imported C prototype.
            if (source->start) return false;
            Symbol* prior = lookup_in(scope_id);
            for (Symbol* item = prior; item; item = item->start ? symbols + (item->start-1) : nullptr) {
                Symbol* other = pair_candidate(item);
                if (!other || other->first.same_as(source->first)) return false;
                if (item->role == FunctionImport) break;
            }
            if (!add(PairImport, source->type, prior) || !take(TK_SEMI)) return false;
            symbols[count-1].label = uint32_t(source - symbols + 1);
            for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_SEMI;
            return true;
        }
        if (source->role == Function || source->role == Definition) {
            if (source->nonempty || spelling("main")) return false;
            if (Symbol* prior = lookup_in(scope_id)) {
                if ((!same_scope && prior->role != FunctionImport) || imported(prior) != source) return false;
                ++pos;
            } else {
                if (!add(FunctionImport)) return false;
                symbols[count-1].start = uint32_t(source - symbols);
                symbols[count-1].alternate = source->alternate;
            }
            if (!take(TK_SEMI)) return false;
            // Calls now bind to the original declaration. There is no
            // additional backend function declaration or symbol to emit.
            for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_SEMI;
            return true;
        }
        // Retain the original type identity and completeness. The C pass
        // gets a real private typedef referring to the source typedef,
        // including its layout, attributes and any forward-declared tag.
        bool tagged = source->role == Opaque && source->type.record && symbols[source->type.record-1].tag_id;
        if (source->role != Alias && source->role != Record && !tagged) return false;
        if (same_scope) {
            // A repeated import of the same typedef adds no C declaration.
            if (!take(TK_IDENT) || !take(TK_SEMI)) return false;
            for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_SEMI;
            return true;
        }
        const uint32_t name = pos;
        if (Symbol* prior = lookup_in(scope_id)) {
            if (prior->role != source->role || !prior->type.same_as(source->type)) return false;
            use_name(pos++, prior->name);
        } else if (!add(source->role, source->type)) return false;
        if (!take(TK_SEMI)) return false;
        ts.d_kind[start] = TK_TYPEDEF;
        for (uint32_t i = start+1; i < name-1; ++i) ts.d_kind[i] = TK_EXTENSION;
        ts.d_kind[name-1] = TK_IDENT;
        use_name(name-1, source->name);
        return true;
    }

    __device__ bool unary_type(Kind k) const {
        return k == Kind::Int || k == Kind::Long || k == Kind::LongLong || k == Kind::Int128 ||
               k == Kind::Float || k == Kind::Double || k == Kind::LongDouble;
    }

    __device__ bool unary_scalar(Scalar& t) {
        if (kind() == TK_INT128) return signed128(t);
        return type(t, false, true) && !t.is_const && !t.volatile_base && unary_type(t.kind);
    }

    // Namespace inline definitions of T f(T x) with a checked absolute
    // value expression. Each body is kept under a private ABI name.
    __device__ bool unary_inline() {
        ts.d_kind[pos++] = TK_STATIC;
        if (spelling("constexpr") && take(TK_IDENT)) ts.d_kind[pos-1] = TK_EXTENSION;
        Scalar t, param;
        if (!unary_scalar(t)) return false;
        Symbol* prior = lookup_in(scope_id);
        for (Symbol* s = prior; s;) {
            if (s->role == FunctionImport) {
                s = imported(s);
                if (!s || s->arity != 1 || s->prototype_only || s->alternate || s->nonempty ||
                    s->array_parameter || s->inline_callee[0] || !unary_type(s->first.kind) ||
                    !s->first.same_as(s->type) || s->first.kind == t.kind) return false;
                break;
            }
            if (s->role != UnaryOverload || s->first.kind == t.kind) return false;
            s = s->start ? &symbols[s->start-1] : nullptr;
        }
        if (!add(UnaryOverload, t, prior) || !take(TK_LPAREN) || !unary_scalar(param) ||
            !param.same_as(t)) return false;
        Symbol& fn = symbols[count-1];
        fn.cxx = fn.internal = true;
        fn.arity = 1;
        fn.first = param;
        a64_mangle::Type sig{};
        if (!param.signature(sig) || !mangle(fn, fn.name, fn.name, &sig) ||
            !add(Value, param) || !take(TK_RPAREN) || !take(TK_LBRACE) ||
            !take(TK_RETURN)) return false;
        if (t.kind == Kind::Int128) {
            if (!int128_abs(&symbols[count-1])) return false;
            pop_symbols(count-1);
            return true;
        }
        if (lookup()) return false;
        const uint32_t builtin_token = pos;
        const char* builtin = t.kind == Kind::Int ? "__builtin_abs" :
                              t.kind == Kind::Long ? "__builtin_labs" :
                              t.kind == Kind::LongLong ? "__builtin_llabs" :
                              t.kind == Kind::Float ? "__builtin_fabsf" :
                              t.kind == Kind::Double ? "__builtin_fabs" : "__builtin_fabsl";
        if (!spelling(builtin) || !take(TK_IDENT) || !take(TK_LPAREN) ||
            lookup() != &symbols[count-1] || !take(TK_IDENT) || !take(TK_RPAREN)) return false;
        pop_symbols(count-1);
        if (t.kind == Kind::LongDouble) {
            // Forward exact matches to the verified builtin. Keep the private
            // definition and its ABI name, as for the other overloads.
            fn.inline_callee[0] = builtin_token;
        } else if (t.kind != Kind::Float && t.kind != Kind::Double) {
            ts.d_flags[pos-1] = abs_marker << 8;
            ++integer_abs;
        }
        return take(TK_SEMI) && take(TK_RBRACE);
    }

    // The initial declaration registers the inline namespace and ABI tag.
    // Reopening can add incomplete class templates visible in the parent.
    // Preserve ownership and reject collisions instead of admitting
    // ambiguous lookup. No tagged storage or function is emitted.
    __device__ bool inline_forwards() {
        uint32_t start = pos++;
        Symbol* space = lookup_in(scope_id);
        if (!space || space->role != InlineNamespace || !take(TK_IDENT) || !take(TK_LBRACE))
            return false;
        for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_SEMI;
        uint32_t owner = uint32_t(space - symbols + 1);
        while (kind() != TK_RBRACE) {
            if (kind() == TK_IDENT && spelling("template")) {
                if (!template_declaration(owner)) return false;
            } else if (kind() == TK_STRUCT || (kind() == TK_IDENT && spelling("class"))) {
                if (!incomplete_class(owner)) return false;
            } else return false;
        }
        if (!take(TK_RBRACE)) return false;
        ts.d_kind[pos-1] = TK_SEMI;
        return true;
    }

    __device__ bool inline_namespace() {
        const uint32_t start = pos++;
        if (!spelling("namespace") || !take(TK_IDENT)) return false;
        Symbol* space = lookup_in(scope_id);
        if (space) {
            if (space->role != InlineNamespace) return false;
            ++pos;
        } else {
            if (!add(InlineNamespace)) return false;
            space = &symbols[count-1];
        }
        if (!take(TK_ATTRIBUTE) || !take(TK_LPAREN) || !take(TK_LPAREN) ||
            !spelling("__abi_tag__") || !take(TK_IDENT) || !take(TK_LPAREN) || kind() != TK_STR)
            return false;
        const char* tag = ts.d_src + ts.d_off[pos];
        unsigned n = ts.d_len[pos];
        if (n < 3 || n > a64_mangle::detail::MaxId + 2 || tag[0] != '"' || tag[n-1] != '"' ||
            !is_ident_start_ch((unsigned char)tag[1])) return false;
        for (unsigned i = 2; i+1 < n; ++i)
            if (!is_ident_cont_ch((unsigned char)tag[i])) return false;
        if (space->label && !dev_streq(ts.d_src + ts.d_off[space->label], ts.d_len[space->label], tag, n))
            return false;
        space->label = pos++;
        if (!take(TK_RPAREN) || !take(TK_RPAREN) || !take(TK_RPAREN) ||
            !take(TK_LBRACE) || !take(TK_RBRACE)) return false;
        for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_SEMI;
        return true;
    }

    // An empty argument list uniquely selects this overload. Default
    // arguments, variadic C++ prototypes and taking addresses are outside
    // the grammar. Keep the body for the backend's empty-call inliner.
    __device__ bool empty_inline() {
        if (!take(TK_INLINE)) return false;
        ts.d_kind[pos-1] = TK_STATIC;
        if (!take(TK_VOID) || (!scope_id && spelling("main"))) return false;
        Symbol* prior = lookup_in(scope_id);
        if (prior && ((prior->role != Function && prior->role != Definition) ||
                      !prior->cxx || !prior->arity || prior->alternate || prior->prototype_only ||
                      prior->internal || prior->label)) return false;
        Scalar result{};
        result.kind = Kind::Void;
        if (!add(Definition, result, prior) || !take(TK_LPAREN) || !take(TK_RPAREN) ||
            !take(TK_LBRACE) || !take(TK_RBRACE)) return false;
        Symbol& fn = symbols[count-1];
        fn.cxx = fn.internal = true;
        return mangle(fn, fn.name, fn.name, nullptr);
    }

    // Parse the callback and context together. For a forced inline
    // definition these are named parameters. For an already indexed C
    // declaration check the exact signature, including the return pointer.
    __device__ bool worker_parameters(bool bind) {
        if (!take(TK_VOID) || !take(TK_STAR) || !take(TK_LPAREN) || !take(TK_STAR)) return false;
        if (bind) {
            if (!add(Callback)) return false;
        } else take(TK_IDENT);
        if (!take(TK_RPAREN) || !take(TK_LPAREN) || !take(TK_VOID) || !take(TK_STAR) ||
            !take(TK_RPAREN) || !take(TK_COMMA) || !take(TK_VOID) || !take(TK_STAR)) return false;
        if (bind) {
            if (!add(Value)) return false;
        } else {
            take(TK_RESTRICT);
            take(TK_IDENT);
        }
        return take(TK_RPAREN);
    }

    // A notification callback returns void and accepts either no
    // arguments or one context pointer. Match the full declarator in
    // both the target prototype and the calling definition.
    __device__ bool notification_parameter(bool bind, bool& context) {
        if (!take(TK_VOID) || !take(TK_LPAREN) || !take(TK_STAR)) return false;
        if (bind) {
            if (!add(Callback)) return false;
        } else take(TK_IDENT);
        if (!take(TK_RPAREN) || !take(TK_LPAREN) || !take(TK_VOID)) return false;
        context = take(TK_STAR);
        return take(TK_RPAREN) && take(TK_RPAREN);
    }

    // The first one or two parameters have already been checked by the
    // declaration parser. Function pointer parameters are not encoded in
    // Scalar, so verify the trailing declarators against the original tokens.
    __device__ bool worker_signature(const Symbol& fn, unsigned arity, Scalar output, bool context = false) {
        Scalar first = fn.first;
        first.restricted = false;
        if (fn.cxx || fn.arity != arity || fn.type.kind != Kind::Int || fn.variadic ||
            fn.array_parameter || !fn.callback_parameter || !first.same_as(output)) return false;
        uint32_t saved = pos;
        pos = fn.name+2;
        unsigned leading = arity == 4 ? 2 : 1;
        for (unsigned i = 0; i < leading; ++i) {
            while (kind() != TK_COMMA) {
                if (kind() == TK_EOF || kind() == TK_LPAREN || kind() == TK_RPAREN) return false;
                ++pos;
            }
            ++pos;
        }
        if (arity == 2) {
            bool actual;
            if (!notification_parameter(false, actual) || actual != context) return false;
        } else if (!worker_parameters(false)) return false;
        pos = saved;
        return true;
    }

    // A three-argument C++ wrapper can insert a GNU null object pointer
    // before a worker callback and its context. Only identity conversions
    // are admitted for the three arguments forwarded by the caller.
    __device__ bool forced_worker(Symbol& fn, unsigned globals) {
        if (!worker_parameters(true) || !take(TK_LBRACE) || !take(TK_RETURN)) return false;
        Symbol* dest = lookup();
        if (!dest || dest->role != Function || dest->internal || dest->requires_second ||
            dest->no_return || dest->deprecated || dest->trailing[0].pointers != 1 ||
            !worker_signature(*dest, 4, fn.first) || !take(TK_IDENT) || !take(TK_LPAREN) ||
            lookup() != symbols+globals || !take(TK_IDENT) || !take(TK_COMMA)) return false;
        fn.label = pos;
        if (!identifier("__null") || !take(TK_COMMA) || lookup() != symbols+globals+1 ||
            !take(TK_IDENT) || !take(TK_COMMA) || lookup() != symbols+globals+2 ||
            !take(TK_IDENT) || !take(TK_RPAREN) || !take(TK_SEMI) || !take(TK_RBRACE)) return false;
        dest->null_forwarded = true;
        fn.role = InlineWorker;
        fn.arity = 3;
        fn.prototype_only = true;
        fn.start = uint32_t(dest - symbols);
        pop_symbols(globals);
        return true;
    }

    __device__ bool worker_body(const Symbol& fn, unsigned globals) {
        if (count != globals+fn.arity || !take(TK_RETURN)) return false;
        Symbol* wrapper = lookup();
        uint32_t call = pos;
        if (!wrapper || wrapper->role != InlineWorker || wrapper->arity != fn.arity ||
            !worker_signature(fn, fn.arity, wrapper->first, wrapper->takes_pointer) ||
            !take(TK_IDENT) || !take(TK_LPAREN)) return false;
        uint32_t comma = pos+1;
        for (unsigned i = 0; i < fn.arity; ++i) {
            if ((i && !take(TK_COMMA)) || lookup() != symbols+globals+i || !take(TK_IDENT)) return false;
        }
        if (!take(TK_RPAREN) || !take(TK_SEMI) || !take(TK_RBRACE)) return false;
        Symbol& dest = symbols[wrapper->start];
        if (!mark_called(dest, call)) return false;
        use_name(call, dest.name);
        if (wrapper->label) insert_null(comma, wrapper->label);
        return true;
    }

    __device__ bool inline_word(Scalar t) const {
        return !t.is_const && t.kind >= Kind::Int && t.kind <= Kind::ULongLong;
    }

    __device__ void insert_null(uint32_t separator, uint32_t literal) {
        ts.d_flags[separator] = null_argument_marker << 8;
        ts.d_val[separator] = literal;
        ++null_arguments;
    }

    __device__ bool inline_parameter(Scalar t) const {
        if (inline_word(t)) return true;
        if (t.is_const || t.restricted) return false;
        if (t.pointers == 2) return t.base == Kind::Void && !t.const_mask;
        return t.pointers == 1 && (t.base == Kind::Void || t.record || t.direct_tag ||
               (t.base >= Kind::Int && t.base <= Kind::ULongLong));
    }

    __device__ bool inline_match(Scalar a, Scalar b) const {
        a.restricted = b.restricted = false;
        return record_match(a, b, true);
    }

    // Forward named arguments exactly once in order. Chained redirects
    // store the final C target only after checking each intermediate type.
    __device__ bool forced_redirect(Symbol& fn, unsigned globals) {
        Symbol* dest = lookup();
        bool discard = fn.type.kind == Kind::Void;
        if (!dest || dest->cxx || dest->internal || dest->array_parameter || dest->inner_restrict ||
            dest->variadic || dest->no_return || dest->must_use || dest->deprecated) return false;
        if (fn.callback_parameter) {
            if (dest->role != Function || !worker_signature(*dest, 2, fn.first, fn.takes_pointer)) return false;
        } else if (dest->prototype_only || (dest->role != Function && dest->role != InlineRedirect &&
                   !(dest->role == Definition && dest->arity == 2 &&
                     dest->inline_callee[0] && dest->inline_callee[1]))) return false;
        if (discard) {
            if (dest->role != Function || dest->type.kind != Kind::Int || fn.arity != 1 ||
                dest->arity != 2 || dest->requires_second || dest->trailing[0].pointers != 1) return false;
        } else if (!dest->type.same_as(fn.type) || dest->arity != fn.arity) return false;
        if (!take(TK_IDENT) || !take(TK_LPAREN)) return false;
        for (unsigned i = 0; i < fn.arity; ++i) {
            Scalar expected = i ? dest->trailing[i-1] : dest->first;
            if (!(fn.callback_parameter && i == 1) && !inline_match(symbols[globals+i].type, expected))
                return false;
            if ((i && !take(TK_COMMA)) || lookup() != symbols+globals+i || !take(TK_IDENT)) return false;
        }
        if (discard) {
            if (!take(TK_COMMA)) return false;
            fn.label = pos;
            if (!identifier("__null")) return false;
            dest->null_forwarded = true;
        }
        if (!take(TK_RPAREN)) return false;
        dest->called = true;
        fn.start = dest->role == InlineRedirect ? dest->start : uint32_t(dest - symbols);
        fn.role = fn.callback_parameter ? InlineWorker : InlineRedirect;
        fn.prototype_only = fn.callback_parameter;
        return true;
    }

    __device__ bool inline_literal() {
        return integer() && ts.d_len[pos-1] <= 10 && ts.d_val[pos-1] <= 0x7fffffffu &&
               !(ts.d_flags[pos-1] & (TF_LONG | TF_UNSIGNED));
    }

    __device__ bool forced_body(Symbol& fn) {
        unsigned globals = count;
        if (kind() == TK_VOID && pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_RPAREN) {
            ++pos;
        } else if (kind() != TK_RPAREN) {
            do {
                if (fn.arity == 3) return false;
                Scalar& param = fn.arity ? fn.trailing[fn.arity-1] : fn.first;
                if (fn.arity == 1 && kind() == TK_VOID && pos+2 < ts.total_tokens &&
                    (ts.d_kind[pos+1] == TK_LPAREN ||
                     (ts.d_kind[pos+1] == TK_STAR && ts.d_kind[pos+2] == TK_LPAREN))) {
                    if (fn.type.kind != Kind::Int || fn.first.pointers != 1 || fn.first.const_mask ||
                        fn.first.base < Kind::Int || fn.first.base > Kind::ULongLong) return false;
                    if (ts.d_kind[pos+1] == TK_STAR) return forced_worker(fn, globals);
                    bool context;
                    if (!notification_parameter(true, context)) return false;
                    fn.takes_pointer = context;
                    fn.arity = 2;
                    fn.callback_parameter = true;
                    break;
                }
                if (!type(param, true) || !inline_parameter(param) || !add(Value, param)) return false;
                ++fn.arity;
            } while (take(TK_COMMA));
        }
        if ((!fn.callback_parameter && !take(TK_RPAREN)) || !take(TK_LBRACE)) return false;
        // Only fold a guard calling a previously checked, side-effect-free
        // nonzero literal. Parse the unreachable else branch in full too.
        bool guarded = take(TK_IF);
        if (guarded) {
            if (!take(TK_LPAREN)) return false;
            Symbol* test = lookup();
            if (!test || test->role != InlineInteger || !test->start || !ts.d_val[test->start] ||
                !take(TK_IDENT) || !empty_args() || !take(TK_RPAREN)) return false;
        }
        if (fn.type.kind != Kind::Void && !take(TK_RETURN)) return false;
        if (kind() == TK_INT) {
            if (guarded || fn.arity || fn.type.kind != Kind::Int || !inline_literal()) return false;
            fn.start = pos-1;
        } else if (!forced_redirect(fn, globals)) return false;
        if (!take(TK_SEMI)) return false;
        if (guarded && fn.type.kind != Kind::Void) {
            if (fn.type.kind != Kind::Int || !take(TK_ELSE) || !take(TK_RETURN)) return false;
            take(TK_MINUS);
            if (!inline_literal() || !take(TK_SEMI)) return false;
        }
        pop_symbols(globals);
        return take(TK_RBRACE);
    }

    __device__ bool redirect_call(const Symbol& fn, uint32_t call, Use use, Scalar result) {
        if (use == ReturnVoid || (fn.type.kind == Kind::Void && use != Discard) ||
            (use == NeedValue && !result.same_as(fn.type)) || !take(TK_LPAREN)) return false;
        for (unsigned i = 0; i < fn.arity; ++i) {
            if (i && !take(TK_COMMA)) return false;
            Symbol* arg = lookup();
            if (!arg || arg->role != Value || ts.d_kind[arg->name+1] == TK_LBRACK ||
                !inline_match(arg->type, i ? fn.trailing[i-1] : fn.first) || !take(TK_IDENT)) return false;
        }
        if (!take(TK_RPAREN) || !take(TK_SEMI)) return false;
        const Symbol& dest = symbols[fn.start];
        if (fn.label) insert_null(pos-2, fn.label);
        if (dest.deprecated || dest.no_return || dest.must_use || dest.prototype_only) return false;
        if (optimize && dest.inline_callee[0]) {
            // The only accepted GNU inline body here is the checked
            // integer comparison. Preserve the original parentheses.
            if (dest.arity != 2 || !dest.inline_callee[1]) return false;
            ts.d_kind[call] = TK_EXTENSION;
            offset_token(call+3, TK_EQ, dest.inline_callee[1]);
        } else use_name(call, dest.name);
        return true;
    }

    // A direct use of an always_inline definition needs no out-of-line
    // C++ symbol. Keep it distinct from a constexpr query: the call is
    // not a valid constant expression merely because its result is known.
    __device__ bool forced_inline() {
        uint32_t start = pos++;
        Scalar result{};
        if (!take(TK_ATTRIBUTE) || !take(TK_LPAREN) || !take(TK_LPAREN) ||
            (!spelling("__always_inline__") && !spelling("always_inline")) || !take(TK_IDENT) ||
            !take(TK_RPAREN) || !take(TK_RPAREN) || !type(result) || result.is_const ||
            (!inline_word(result) && result.kind != Kind::Void &&
             !(result.pointers == 1 && result.base == Kind::Void && !result.const_mask && !result.restricted)) ||
            spelling("main") || !add(InlineInteger, result) || !take(TK_LPAREN) ||
            !forced_body(symbols[count-1])) return false;
        for (uint32_t i = start; i < pos; ++i) {
            ts.d_kind[i] = TK_SEMI;
            ts.d_flags[i] = 0;
        }
        return true;
    }

    __device__ bool inline_helper() {
        bool always = false, visible = false;
        while (take(TK_ATTRIBUTE)) {
            if (!take(TK_LPAREN) || !take(TK_LPAREN)) return false;
            do {
                if (!always && spelling("__always_inline__")) {
                    always = true;
                    ++pos;
                } else if (!visible && spelling("__visibility__")) {
                    visible = true;
                    ++pos;
                    if (!take(TK_LPAREN) || (!spelling("\"default\"") && !spelling("\"hidden\"") &&
                        !spelling("\"protected\"")) || !take(TK_STR) || !take(TK_RPAREN)) return false;
                } else return false;
            } while (take(TK_COMMA));
            if (!take(TK_RPAREN) || !take(TK_RPAREN)) return false;
        }
        if (kind() == TK_INLINE) return always && empty_inline();
        if (!spelling("constexpr") || !take(TK_IDENT)) return false;
        ts.d_kind[pos-1] = TK_STATIC;
        Scalar result;
        if (!take(TK_INLINE) || !type(result) || result.kind != Kind::Bool || result.is_const ||
            (!scope_id && spelling("main")) || !add(ConstantQuery, result) || !take(TK_LPAREN) ||
            !take(TK_RPAREN) || !spelling("noexcept") || !take(TK_IDENT)) return false;
        ts.d_kind[pos-1] = TK_EXTENSION;
        Symbol& fn = symbols[count-1];
        fn.cxx = fn.internal = fn.nothrow = true;
        if (!mangle(fn, fn.name, fn.name, nullptr) || !take(TK_LBRACE) || !take(TK_RETURN)) return false;
        if (kind() == TK_IDENT && (spelling("true") || spelling("false"))) {
            // A literal result has the same value in both contexts. Keep
            // its lowered token to distinguish it from a contextual query.
            fn.start = pos;
            ts.d_val[pos] = spelling("true");
            ts.d_kind[pos++] = TK_INT;
        } else if (!spelling("__builtin_is_constant_evaluated") || !take(TK_IDENT) ||
                   !evaluate_query(false)) return false;
        return take(TK_SEMI) && take(TK_RBRACE);
    }

    // This subset can decide boolean literals, integers and constant
    // evaluation queries without invoking the C expression generator.
    __device__ bool static_assertion() {
        const uint32_t start = pos++;
        if (!take(TK_LPAREN)) return false;
        bool negate = take(TK_BANG), value;
        if (!negate && kind() == TK_LPAREN) {
            uint32_t result, expected;
            if (!enum_expression(&result) || !take(TK_EQ) || !shift_literal(expected)) return false;
            value = result == expected;
        } else if (!negate && (kind() == TK_SIZEOF || (kind() == TK_IDENT && spelling("alignof")))) {
            bool alignment = kind() != TK_SIZEOF;
            ++pos;
            if (!take(TK_LPAREN)) return false;
            unsigned size;
            Symbol* object = lookup();
            if (!alignment && object && (object->role == ExternalArray || (object->role == Value && object->start))) {
                if (!external_size(*object, size)) return false;
            } else {
                Scalar measured;
                uint32_t old_wide = wide, old_narrow = narrow;
                if (!layout_type(measured, alignment)) return false;
                // Evaluated assertions need no downstream token expansion.
                wide = old_wide;
                narrow = old_narrow;
                size = layout_size(measured, alignment);
            }
            if (!take(TK_RPAREN)) return false;
            if (!size || !take(TK_EQ) || !integer()) return false;
            value = size == ts.d_val[pos-1];
        } else if (kind() == TK_INT) {
            if (!integer()) return false;
            value = ts.d_val[pos-1] != 0;
        } else if (kind() == TK_IDENT && (spelling("true") || spelling("false"))) {
            value = spelling("true");
            ++pos;
        } else {
            Symbol* helper = nullptr;
            if (!spelling("__builtin_is_constant_evaluated")) {
                helper = resolve();
                if (!helper) return false;
            }
            if (helper && constant_role(helper->role)) {
                Kind k;
                uint32_t result, expected;
                if (!constant_read(*helper, k, result)) return false;
                if (take(TK_EQ)) {
                    if (negate || !constant_literal(k, expected)) return false;
                    value = result == expected;
                } else value = result != 0;
            } else if (!take(TK_IDENT)) return false;
            else if (helper && helper->role == EnumConversion) {
                uint32_t result, expected, old_wide = wide, old_narrow = narrow;
                if (negate || !enum_conversion(*helper, pos-1, Kind::Void, false, &result) ||
                    !take(TK_EQ) || !shift_literal(expected)) return false;
                wide = old_wide;
                narrow = old_narrow;
                value = result == expected;
            } else {
                if ((helper && helper->role != ConstantQuery) || !evaluate_query(true, helper)) return false;
                value = ts.d_val[pos-2] != 0;
            }
        }
        if (value == negate) { pos = start; return false; }
        if (take(TK_COMMA) && !take(TK_STR)) return false;
        if (!take(TK_RPAREN) || !take(TK_SEMI)) return false;
        for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_SEMI;
        return true;
    }

    // A second spelling of the same assembly symbol must not make a
    // returns_twice function callable through an ordinary prototype.
    __device__ bool distinct_return_targets() const {
        for (unsigned id = returns_twice; id; id = symbols[id-1].start) {
            const Symbol& target = symbols[id-1];
            uint32_t name = target.label ? target.label : target.name;
            unsigned quote = target.label ? 1 : 0;
            for (unsigned i = 0; i < count; ++i) {
                const Symbol& other = symbols[i];
                if (i+1 == id || (other.role != Function && other.role != Definition &&
                    other.role != BlockFunction && other.role != ReturnsTwice)) continue;
                uint32_t token = other.label ? other.label : other.name;
                unsigned strip = other.label ? 1 : 0;
                if (dev_streq(ts.d_src + ts.d_off[name] + quote, ts.d_len[name] - 2*quote,
                              ts.d_src + ts.d_off[token] + strip, ts.d_len[token] - 2*strip)) return false;
            }
        }
        return true;
    }

    __device__ bool lower() {
        // The top two bits of backend name offsets identify PCH/synthetic strings.
        if (ts.src_size > 0x40000000u - source_tail) return false;
        if (index)
            for (unsigned i=0; i<SymbolIndex::buckets; ++i) index->head[i] = 0;
        Linkage scopes[32];
        unsigned blocks = 0, visibility_depth = 0, namespace_blocks = 0;
        uint8_t visibility_stack[32], outer_visibility = 0;
        unsigned outer_depth = 0;
        bool attributed_namespace = false;
        while (kind() != TK_EOF) {
            if (take(TK_SEMI)) continue;
            if (kind() == TK_HASH) {
                if (!pragma_visibility(visibility_stack, visibility_depth) ||
                    (attributed_namespace && visibility_depth < outer_depth)) return false;
                continue;
            }
            if (kind() == TK_RBRACE && blocks > namespace_blocks) {
                --blocks;
                ts.d_kind[pos++] = TK_SEMI;
                continue;
            }
            if (scope_id && take(TK_RBRACE)) {
                if (attributed_namespace) {
                    if (visibility_depth != outer_depth) return false;
                    visibility = outer_visibility;
                    attributed_namespace = false;
                }
                scope_id = 0;
                namespace_blocks = 0;
                ts.d_kind[pos-1] = TK_SEMI;
                continue;
            }
            if (kind() == TK_IDENT && spelling("static_assert")) {
                if (!static_assertion()) return false;
                continue;
            }
            if (kind() == TK_LBRACK) {
                uint32_t start = pos;
                if (!scope_id || blocks != namespace_blocks || !attributed_enum_function(0)) return false;
                // Direct uses instantiate the checked operation in place.
                for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_SEMI;
                continue;
            }
            if (!scope_id && kind() == TK_IDENT && spelling("class")) {
                if (!layout_class()) return false;
                continue;
            }
            if (scope_id && (kind() == TK_STRUCT || (kind() == TK_IDENT && spelling("class")))) {
                if (blocks != namespace_blocks || !incomplete_class()) return false;
                continue;
            }
            if (kind() == TK_IDENT && spelling("template")) {
                if (blocks != namespace_blocks || !template_declaration()) return false;
                continue;
            }
            if (kind() == TK_IDENT && spelling("using")) {
                bool alias = pos+2 < ts.total_tokens && ts.d_kind[pos+2] == TK_ASSIGN;
                if (blocks != namespace_blocks ||
                    !(alias ? constant_alias(pos) : scope_id ? using_declaration() : global_using())) return false;
                continue;
            }
            // GNU __extension__ can qualify an inline function definition.
            const bool extended_inline = kind() == TK_EXTENSION && pos+1 < ts.total_tokens &&
                                         ts.d_kind[pos+1] == TK_INLINE;
            if (scope_id && (kind() == TK_INLINE || extended_inline)) {
                if (blocks != namespace_blocks) return false;
                if (extended_inline) ++pos;
                ++pos;
                bool space = !extended_inline && spelling("namespace");
                Symbol* result = lookup();
                bool pair = !extended_inline && result && result->role == Record;
                --pos;
                if (!(space ? inline_namespace() : pair ? pair_inline() : unary_inline())) return false;
                continue;
            }
            if (!blocks && !scope_id && kind() == TK_INLINE) {
                if (!forced_inline()) return false;
                continue;
            }
            if (!blocks && (kind() == TK_ATTRIBUTE || (kind() == TK_IDENT && spelling("constexpr")))) {
                if (!inline_helper()) return false;
                continue;
            }
            if (kind() == TK_IDENT && spelling("namespace")) {
                if (scope_id) {
                    if (blocks != namespace_blocks || !inline_forwards()) return false;
                    continue;
                }
                if (blocks && scopes[blocks-1] != Cxx) return false;
                uint32_t start = pos++;
                Symbol* space = lookup_in(0);
                if (space) {
                    if (space->role != Namespace) return false;
                    ++pos;
                } else {
                    if (!add(Namespace)) return false;
                    space = symbols + count - 1;
                }
                if (take(TK_ATTRIBUTE)) {
                    outer_depth = visibility_depth;
                    outer_visibility = visibility;
                    if (!namespace_visibility()) return false;
                    attributed_namespace = true;
                }
                if (!take(TK_LBRACE)) return false;
                namespace_blocks = blocks;
                scope_id = uint16_t(space - symbols + 1);
                for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_SEMI;
                continue;
            }
            if (take(TK_EXTENSION) && kind() != TK_EXTERN && kind() != TK_TYPEDEF &&
                kind() != TK_STATIC && kind() != TK_ENUM) return false;
            if (kind() == TK_ENUM && pos+1 < ts.total_tokens) {
                ++pos;
                if (kind() == TK_STRUCT || (kind() == TK_IDENT && spelling("class"))) {
                    if (!scoped_enum()) return false;
                    continue;
                }
                --pos;
            }
            if (kind() == TK_ENUM && pos+2 < ts.total_tokens &&
                (ts.d_kind[pos+1] == TK_LBRACE || ts.d_kind[pos+2] == TK_LBRACE)) {
                ++pos;
                if (scope_id || !enumeration(false)) return false;
                continue;
            }
            if (take(TK_STRUCT) || take(TK_UNION)) {
                if (scope_id || !record(false) || !take(TK_SEMI)) return false;
                continue;
            }
            if (take(TK_TYPEDEF)) {
                if (take(TK_ENUM)) {
                    if (scope_id || !enumeration(true)) return false;
                    continue;
                }
                if (scope_id && (kind() == TK_STRUCT || kind() == TK_UNION ||
                                 kind() == TK_BUILTIN_VA_LIST)) return false;
                if (take(TK_STRUCT) || take(TK_UNION)) {
                    if (!record(true)) return false;
                    if (take(TK_ATTRIBUTE)) {
                        // Keep the attribute after the typedef name. Moving it
                        // to the closing brace would change the record itself.
                        if (symbols[count-1].role != Record || !take(TK_LPAREN) || !take(TK_LPAREN) ||
                            (!spelling("aligned") && !spelling("__aligned__")) || !take(TK_IDENT)) return false;
                        if (take(TK_LPAREN) && (!integer() || ts.d_len[pos-1] > 16 ||
                            ts.d_val[pos-1] != 16 || !take(TK_RPAREN))) return false;
                        if (!take(TK_RPAREN) || !take(TK_RPAREN)) return false;
                        symbols[count-1].label = 16;
                    }
                } else if (take(TK_BUILTIN_VA_LIST)) {
                    if (!va_list_alias()) return false;
                } else {
                    Symbol* source = lookup();
                    if (source && source->role == OffsetClass) {
                        if (!offset_alias(*source)) return false;
                        continue;
                    }
                    if (source && source->role == ClassTemplate) {
                        if (!class_alias(*source)) return false;
                        continue;
                    }
                    if (source && (source->role == Record || source->role == Opaque ||
                                   source->role == VaList || source->role == CallbackType) &&
                        pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_IDENT) {
                        ++pos;
                        if (scope_id) return false;
                        if (source->role == VaList) {
                            if (!va_list_alias()) return false;
                        } else {
                            if (!add(source->role, source->type)) return false;
                            if (source->role == CallbackType) symbols[count-1].start = source->start;
                        }
                    } else {
                        Scalar t;
                        uint32_t start = pos;
                        if (!type(t, false, true, nullptr, TypeUse::Typedef)) return false;
                        if (kind() == TK_IDENT && pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_LBRACK) {
                            if (!array_alias(t)) return false;
                            continue;
                        }
                        if (t.wide_integer() && (kind() == TK_LPAREN ||
                            (pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_LPAREN))) return false;
                        if (kind() == TK_LPAREN) {
                            if (scope_id || !callback_pointer(t, true) || !take(TK_SEMI)) return false;
                            continue;
                        }
                        if (pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_ATTRIBUTE &&
                            !(t.wide_integer() ? natural_alignment(t) : integer_mode(start, t))) return false;
                        Symbol* prior = lookup_in(scope_id);
                        if (prior) {
                            if (prior->role != Alias || t.kind == Kind::Invalid ||
                                !prior->type.same_as(t)) return false;
                            if (scope_id) use_name(pos, prior->name);
                            ++pos;
                        } else if (pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_LPAREN) {
                            if (scope_id || t.layout_only() || !add(Opaque) || !callback_parameters()) return false;
                        } else if (!add(Alias, t)) return false;
                    }
                }
                if (!take(TK_SEMI)) return false;
                continue;
            }
            if (kind() == TK_IDENT && spelling("thread_local")) {
                if (scope_id || !thread_definition()) return false;
                continue;
            }
            bool external = take(TK_EXTERN);
            bool single = external && kind() == TK_STR;
            Linkage linkage = blocks ? scopes[blocks-1] : Inherit;
            if (single) {
                if (spelling("\"C\"") && !scope_id) linkage = C;
                else if (spelling("\"C++\"")) linkage = Cxx;
                else return false;
                ts.d_kind[pos-1] = TK_SEMI;
                ts.d_kind[pos++] = TK_SEMI;
                if (kind() == TK_LBRACE) {
                    if (blocks == 32) return false;
                    scopes[blocks++] = linkage;
                    ts.d_kind[pos++] = TK_SEMI;
                    continue;
                }
            }
            if (single && linkage == Cxx && kind() == TK_ATTRIBUTE) {
                uint32_t start = pos - 1; // linkage string becomes static for an inline body
                bool always;
                if (!terminal_attributes(always)) return false;
                if (always ? !terminal_forwarder(start) : !declaration(true, Cxx, false, false, true))
                    return false;
                continue;
            }
            // A linkage block permits static functions. GCC keeps their
            // local C names. A single linkage declaration implies extern.
            bool internal = !external && take(TK_STATIC);
            if (internal) take(TK_INLINE);
            if (!declaration(single, linkage, external && !single, internal)) return false;
        }
        return !blocks && !scope_id && !visibility_depth && pos + 1 == ts.total_tokens &&
               distinct_return_targets() && expand_types();
    }
};
} // namespace gpu_cxx

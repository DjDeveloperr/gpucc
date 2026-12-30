CC := gcc
NVCC := nvcc
GPU_ARCH ?= $(shell nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | head -n1 | tr -d '.' | sed 's/^/sm_/' | grep -E '^sm_[0-9]+$$' || echo sm_75)
NVCC_FLAGS := -O2 --ptxas-options=-O1 -arch=$(GPU_ARCH) -std=c++17

OBJS := build/frontend.o build/arch_abc.o build/arch_d.o build/main.o

all: build/gpucc build/gpucc-client

build:
	mkdir -p build

build/gpucc-client: src/gpucc_client.c | build
	$(CC) -O2 -Wall -Wextra $< -o $@

build/frontend.o: src/frontend.cu src/input_macro_maps.hpp src/include_probe.hpp src/common.cuh src/compiler_api.hpp src/gpu_preprocess.cuh src/pp_checkpoint.cuh src/gpu_lexer.cuh src/gpu_struct_index.cuh src/gpu_cxx.cuh src/gpu_a64_mangle.cuh src/gpu_rust.cuh src/rust_cfg.hpp | build
	$(NVCC) -O3 --ptxas-options=-O3 -arch=$(GPU_ARCH) -std=c++17 -c $< -o $@

build/arch_abc.o: src/arch_abc.cu src/common.cuh src/compiler_api.hpp src/gpu_x86_enc.cuh src/gpu_types.cuh src/gpu_decl_pass.cuh src/gpu_func_codegen.cuh src/gpu_elf.cuh src/gpu_elf_format.cuh src/gpu_a64_dwarf.cuh src/gpu_a64_module_asm.cuh | build
	$(NVCC) $(NVCC_FLAGS) -c $< -o $@

build/arch_d.o: src/arch_d.cu src/common.cuh src/compiler_api.hpp src/gpu_x86_enc.cuh src/gpu_types.cuh src/gpu_decl_pass.cuh src/gpu_func_codegen.cuh src/gpu_ir.cuh src/gpu_aarch64.cuh $(wildcard src/gpu_a64_*.cuh) src/gpu_parse_lean.cuh src/gpu_elf.cuh src/gpu_elf_format.cuh src/host_asm_emit.hpp src/host_mini_x86_asm.hpp src/host_elf_merge.hpp | build
	$(NVCC) -O3 -Xcompiler -O3,-mavx2 --ptxas-options=-O2 -arch=$(GPU_ARCH) -std=c++17 -c $< -o $@

build/main.o: src/main.cu src/input_macro_maps.hpp src/include_probe.hpp src/input_defines.hpp src/arm64_cxx_dirs.hpp src/rust_cfg.hpp src/rust_options.hpp src/common.cuh src/compiler_api.hpp src/host_vfs.hpp src/gpu_elf_format.cuh src/gpu_a64_data_asm.cuh src/gpu_a64_asm_rows.cuh src/gpu_a64_text_asm.cuh src/gpu_a64_asm_sections.cuh src/gpu_a64_asm_multisection.cuh src/gpu_a64_logical.cuh src/gpu_a64_vector_asm.cuh src/gpu_a64_system.cuh | build
	$(NVCC) -O3 -Xcompiler -O3,-mavx2 --ptxas-options=-O1 -arch=$(GPU_ARCH) -std=c++17 -c $< -o $@

build/gpucc: $(OBJS)
	$(NVCC) $(NVCC_FLAGS) $(OBJS) -o $@

test: all
	./tests/lexer-dfa.sh
	./tests/host-pin.sh
	./tests/pinned-transfer.sh
	./tests/daemon-cwd.sh
	./tests/preprocess-stringify.sh
	./tests/expression-depth.sh
	@echo "==> Running C99 torture suite (Arch D)..."
	./build/gpucc tests/c99_torture.c -lm -o build/test_c99_torture && ./build/test_c99_torture
	@echo "==> Running kernel features test suite..."
	./build/gpucc -D__GNUC__=13 -funsigned-char tests/kernel_features_test.c -o build/test_kernel_features && ./build/test_kernel_features
	@echo "==> Running inline asm torture suite..."
	./build/gpucc tests/asm_torture.c -o build/test_asm_torture && ./build/test_asm_torture
	@echo "==> All test suites passed!"

clean:
	rm -f build/*.o build/gpucc build/gpucc-client build/test_*

.PHONY: all test clean

.PHONY: test-aarch64
test-aarch64: all
	./tests/expression-depth.sh aarch64
	./tests/aarch64/run.sh
	./tests/aarch64/debug.sh
	./tests/aarch64/diagnostics.sh
	./tests/aarch64/format-level.sh
	./tests/aarch64/attributes.sh
	./tests/aarch64/noreturn.sh
	./tests/aarch64/fields.sh
	./tests/aarch64/large-switch.sh
	./tests/aarch64/ratio.sh
	./tests/aarch64/enum-bits.sh
	./tests/aarch64/small-memory.sh
	./tests/aarch64/zero-aggregate.sh
	./tests/aarch64/short-circuit.sh
	./tests/aarch64/prototype-linkage.sh
	./tests/aarch64/tls.sh
	./tests/aarch64/data-asm.sh
	./tests/aarch64/module-asm.sh
	./tests/aarch64/fabsl.sh
	./tests/aarch64/sign-clear.sh
	./tests/aarch64/wide-abs.sh
	./tests/aarch64/intabs.sh
	./tests/aarch64/cxx.sh
	./tests/aarch64/rust.sh ./build/gpucc
	./tests/aarch64/literals.sh
	./tests/aarch64/compound.sh
	./tests/aarch64/nested-abi.sh
	./tests/aarch64/empty-abi.sh
	./tests/aarch64/many-args.sh
	./tests/aarch64/alternatives.sh
	./tests/aarch64/alt-load.sh --gpu
	./tests/aarch64/constant-rows.sh
	./tests/aarch64/compound-array.sh
	./tests/aarch64/call-sequence.sh
	./tests/aarch64/retained-callback.sh
	./tests/aarch64/initcall.sh
	./tests/aarch64/pp-checkpoint.sh
	./tests/aarch64/sysreg-asm.sh
	./tests/aarch64/generic-call.sh
	./tests/aarch64/maytrap.sh
	./tests/aarch64/neon32.sh
	./tests/aarch64/neon-widen.sh
	./tests/aarch64/call-stack.sh
	./tests/aarch64/constant-store.sh
	./tests/aarch64/indexed-pair.sh
	./tests/aarch64/integer-fold.sh
	./tests/aarch64/kernel-leaf.sh
	./tests/aarch64/large-zero.sh
	./tests/aarch64/literal-pool.sh
	./tests/aarch64/local-statics.sh
	./tests/aarch64/offset-load.sh
	./tests/aarch64/prepend-bool.sh
	./tests/aarch64/stdio.sh
	./tests/aarch64/vararg-forward.sh
	./tests/aarch64/zero-branch.sh

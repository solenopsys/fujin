# compiler

Compiler for the Fujin (`.fjc`) smart-contract language targeting native **Revolution** routines (`MCB1`).

## Pipeline

```text
.fjc (+ relative imports)
  ↓ ast (lexer + flat SoA AST)
  ↓ sema (names, types, flow-narrowing, recursion check, wire schemas)
  ↓ codegen_llvm (checked LLVM IR + canonical wire codecs + Revolution microcore_entry adapter)
  ↓ LLVM (opt → llc → ld.lld with native_block.ld)
  ↓ pack_mcb.py → aarch64.mcb / riscv64.mcb / x86_64.mcb
```

## Usage

```bash
# Run all tests (IR, 3-arch MCB1, live x86_64 MCB execution via Revolution abi.rutine.Call)
zig build test

# Build the CLI
zig build

# Compile a contract to an MCB1 routine
./zig-out/bin/fujin-compile ../examples/04_quote.fjc --arch x86_64 --opt O2 -o /tmp/quote.mcb

# Print generated LLVM IR
./zig-out/bin/fujin-compile ../examples/04_quote.fjc --emit-ir
```

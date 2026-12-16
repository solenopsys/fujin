![Fujin logo](./logo-fujin.png)

# Fujin

**Fujin** (`.fjc`) is a deterministic, statically typed smart-contract language designed for the **Evolution** blockchain and native execution as **Revolution** routines (`MCB1`).

A Fujin contract receives a canonical binary message, executes synchronous internal functions with checked fixed-width integer arithmetic and bounded resources, and emits typed messages to other contracts after atomic transaction commit.

## Key Properties

- **Deterministic across architectures**: single observable semantics across `aarch64`, `riscv64`, and `x86_64` — no floating-point types, no heap/GC, no recursion, no undefined behavior.
- **Checked arithmetic & bounds**: fixed-width integers (`u8`–`u128`, `i8`–`i128`), checked overflow/underflow/division/shifts, fixed-size arrays (`T[N]`), bounded UTF-8 strings (`string[N]`), nominal records, tagged unions (`kind`), and `T | null` optionals with flow-narrowing.
- **Actor-style contract boundary**: a single `export function process(msg: T)` entry point per contract, synchronous local functions with `return`, and buffered `emit(to, value)` / `log(value)` / `reject(code)` transaction effects.
- **Direct LLVM IR → MCB1 compilation**: compiles `.fjc` directly to verified LLVM IR with Revolution `microcore_entry` ABI adapters and canonical little-endian wire codecs, then lowers via LLVM (`opt` → `llc` → `ld.lld`) and `pack_mcb.py` into relocatable `MCB1` native blocks.

## Repository Layout

| Directory | Description |
| --- | --- |
| [`ast/`](./ast) | Zero-dependency Zig 0.17 lexer, flat Data-Oriented AST (`MultiArrayList` + typed indices), recursive-descent + Pratt parser, S-expression dumper, and unit/corpus tests. |
| [`compiler/`](./compiler) | Zig 0.17 compiler: relative module loader, semantic & type checker, flow-narrowing, recursion check, canonical wire codecs, checked LLVM IR code generator, Revolution `abi.rutine.Call` adapter, LLVM → `MCB1` toolchain driver, and `fujin-compile` CLI. |
| [`examples/`](./examples) | Reference `.fjc` contract and library samples (`01_primitives.fjc` – `11_messages.fjc`) covering primitives, arithmetic, loops, tagged unions, arrays, imports/exports, and messaging. |
| [`tree-sitter/`](./tree-sitter) | Clean Tree-sitter grammar (ABI 14) for `.fjc` with highlight, bracket, indent, and outline queries and corpus tests. |
| [`zed/`](./zed) | Zed editor extension packaging the compiled `fujin.wasm` grammar and language queries for `.fjc` syntax highlighting. |

## Quick Start

Requires **Zig 0.17** and **LLVM 21** (`opt`, `llc`, `ld.lld`) + **Python 3** for `MCB1` packaging.

```bash
# 1. Run AST & parser tests (including all 11 samples)
cd ast && zig build test

# 2. Run compiler tests (3-arch MCB1 build + live x86_64 Revolution ABI execution)
cd ../compiler && zig build test

# 3. Build the CLI and compile a contract to a native Revolution MCB1 routine
zig build
./zig-out/bin/fujin-compile ../examples/04_quote.fjc --arch aarch64 --opt O2 -o /tmp/quote.mcb

# Emit LLVM IR only
./zig-out/bin/fujin-compile ../examples/04_quote.fjc --emit-ir
```

### Example Contract (`examples/04_quote.fjc`)

```fujin
type Quote = {
    id: u64
    amount: u128
}

type Price = {
    id: u64
    fee: u128
    net: u128
}

function feeFor(amount: u128): u128 {
    return amount / 1000
}

export function process(msg: Quote) {
    const fee = feeFor(msg.amount)
    const reply: Price = {
        id: msg.id,
        fee: fee,
        net: msg.amount - fee
    }
    emit(sender(), reply)
}
```

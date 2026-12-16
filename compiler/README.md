# fujin-compiler

Компилятор языка смарт-контрактов Fujin (`.fjc`) в нативные рутины **Revolution** (`MCB1`).

## Пайплайн

```text
.fjc (+ относительные import)
  ↓ fujin-ast (лексер + плоский AST)
  ↓ sema (имена, типы, flow-narrowing, запрет рекурсии, wire-схемы)
  ↓ codegen_llvm (проверяемый LLVM IR + кодеки + адаптер microcore_entry под Revolution ABI)
  ↓ LLVM (opt → llc → ld.lld с tools/native_block.ld)
  ↓ pack_mcb.py → aarch64.mcb / riscv64.mcb / x86_64.mcb
```

## Использование

```bash
# Прогнать все тесты (IR, 3-arch MCB1, живое исполнение x86_64 MCB через Revolution abi.rutine.Call)
zig build test

# Собрать CLI
zig build

# Скомпилировать контракт в MCB1
./zig-out/bin/fujin-compile ../../rd/new-lang-fujin/fujin/samples/04_quote.fjc --arch x86_64 --opt O2 -o /tmp/quote.mcb

# Вывести сгенерированный LLVM IR
./zig-out/bin/fujin-compile ../../rd/new-lang-fujin/fujin/samples/04_quote.fjc --emit-ir
```

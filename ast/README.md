# ast

Zero-dependency Zig 0.17 lexer, flat Data-Oriented AST (`std.zig.Ast` style), and parser for the Fujin (`.fjc`) smart-contract language.

## Features

- **Zero dependencies**: pure Zig 0.17 with no C dependencies and no `f64` number parsing in the lexer.
- **Data-Oriented AST**: flat `MultiArrayList(Token)`, `MultiArrayList(Node)`, and `extra_data: []u32` buffers with typed `NodeIndex` / `TokenIndex` handles for predictable memory usage and fast downstream passes (name resolution, type checking, effects, bounds, LLVM IR).
- **Full Fujin `.fjc` syntax coverage**:
  - `import { ... } from "..."`, `export`, `type`, `function`
  - Primitives, fixed arrays `T[N]`, bounded UTF-8 strings `string[N]`, records `{ ... }`, tagged unions `{ kind: "..." } | ...`, and `T | null`
  - `const` / `let`, `if` / `else`, `match (x.kind) { "tag" => { ... } }`, `for (i in lo..hi)`, `break`, `continue`, `return`, `=`, `+=`, `-=`
  - Pratt expression parser with exact operator precedence and explicit rejection of chained comparisons (`a < b < c`)
  - Bounded nesting depth and structured diagnostics without panics

## Running Tests

```bash
zig build test
```

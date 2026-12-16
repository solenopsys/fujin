# Fujin Examples

Each contract is compiled independently. Regular functions take multiple arguments and return values via `return`. The single external entry point of a contract is `export function process(msg: T)`. Calling `emit(sender(), reply)` appends a typed response to the transaction's outgoing messages. Library modules export types and functions without an entry point.

| File | What to verify |
| --- | --- |
| [01 · Primitives](01_primitives.fjc) | Reply preserves `id`. Price `3.14` is represented as `314` in hundredths. |
| [02 · Shared Types](02_simple_type.fjc) | Library module imported by 09 and 10. Missing `email` is encoded as `null`. |
| [03 · Addition](03_add.fjc) | `20` and `22` yield `42`. `MAX_I32 + 1` rejects without emitting a reply. |
| [04 · Quote Fee](04_quote.fjc) | For `amount = 2501`, `fee = 2` and `net = 2499`. |
| [05 · Bounded Loop](05_for.fjc) | For the first three items `7`, `-2`, and `4`, the sum is `9`. `count = 9` is rejected. |
| [06 · Tagged Union](06_union.fjc) | Unfinished task returns `null`. Finished task with `result = 0` preserves zero. |
| [07 · Value Pair](07_pair.fjc) | Concrete types for amounts. Between `30` and `12`, selects `12`. |
| [08 · Arrays](08_arrays.fjc) | For `count = 0`, result contains `null` and `[0, 0]`. For `count = 1`, the second prefix element is zero. |
| [09 · Fields & Indexing](09_fields.fjc) | Point `(2, 5)` shifted by `[3, -1]` becomes `(5, 4)`. |
| [10 · Import & Export](10_import_export.fjc) | Email presence check runs locally. An empty string `""` is distinct from `null`. |
| [11 · Commands & Events](11_messages.fjc) | Two command variants routed through one function. Voter identity is taken from `sender()`. |

In `11_messages.fjc`, the user interface stays outside the contract. The sample records the sender's statement via `log` and emits a confirmation back to `sender()`. Vote tallying, eligibility checks, and double-voting protection are intentionally omitted.

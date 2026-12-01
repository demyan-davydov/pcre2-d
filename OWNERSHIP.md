# Ownership and threading rules

| Type | Owns | Copy | Destroy |
|---|---|---|---|
| `Regex` | nothing: an immutable pointer to the compiled pattern (a GC block whose finalizer frees the `pcre2_code` and its JIT code) | plain copy, any qualifier | nothing; the GC frees the pattern once no copy is left |
| `MatchData` | `pcre2_match_data`, match context, JIT stack, a malloc'd repair buffer for `matchLossy`/`matchesLossy`; no reference on any `Regex` | not copyable | frees scratch |
| `Matches` (range) | a copy of its `Regex`; points to a `MatchData` (and, from `matchesLossy`, into its repair buffer) | plain copy | nothing |

- Only `Regex.compile` uses the GC (it allocates the pattern's block there); the rest of the API is `@nogc`, and all
  of it is `nothrow`. Compile errors and match failures are values
  (`CompileError`, `MatchStatus`); inputs are `const(wchar)[]` borrowed for the call; outputs are offsets
  (`Capture`) into the caller's subject, or slices of caller buffers (`getErrorMessage`). The one exception to
  "slice of a caller buffer": `Regex.namedGroup` returns a slice of the compiled pattern's name table
  (valid while any copy of that `Regex` lives).
- `Regex` is immutable after `compile` and may be copied to and matched from any number of threads. The type system
  says so with `immutable Regex`: having no mutable indirection, it converts to and from every qualifier as a plain
  value, and so does a struct of regexes and immutable data.
- The pattern lives while the GC sees a copy of its `Regex` (on a stack, in a register, in GC memory, in a range).
  A copy kept only in memory the GC does not scan (malloc'd, C-owned) does not count: register that memory with
  `GC.addRange`, or keep a copy the GC sees. The finalizer frees the PCRE2 code after druntime has resumed the other
  threads, so it never waits for a lock a stopped thread holds; when the program ends, the GC may leave the last
  patterns unfreed, which is harmless.
- `MatchData` is single-threaded: one per (thread, regex). Matching takes no lock and does not allocate on the GC heap
  (PCRE2 itself may malloc for large backtracking in the interpreter, bounded by `Limits.heap`).
- `Matches` and the `MatchData` it points to must not outlive each other's use; the subject slice must stay alive
  and unchanged during iteration. The range's own copy of the `Regex` keeps the pattern alive.
- `Regex.id` is a process-unique number given at `compile`; copies share it.
- The repair buffer of a `MatchData` is rewritten by every `matchLossy` / `matchesLossy` call on it. A range made by
  `matchesLossy` notices this and ends with `MatchStatus.error` instead of reading the rewritten (or freed) buffer;
  it is freed with the `MatchData`.
- `Regex.compile` and `MatchData`'s destructor are `pure` by an explicit cast of the (impure) compile and free
  functions: the process-unique `id` and the C allocations are not observable through the type system. `Regex`
  holds its payload through an immutable pointer to a type without a body, so the compiler sees no mutable
  indirection in it.

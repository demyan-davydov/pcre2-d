# Changelog

## 0.3.0 (2026-12-01)

Breaking: `Regex` is a handle the GC owns, and `Regex.compile` is no longer `@nogc`.

- Why: 0.2.0 counted the references of a `Regex` by copy constructors, and druntime does not call a copy constructor
  when it moves the elements of a GC array (`~=` into a new block, `std.array.array`), while it does finalize the old
  block. A `Regex` held in a GC array was then freed too early (a use after free, heap corruption) or never.
- `Regex` holds an immutable pointer to the compiled pattern and nothing else: no copy constructor, `opAssign`,
  destructor or count. The pattern is a GC block whose finalizer frees the PCRE2 code and its JIT code once no copy
  of the handle is left. Copies of any qualifier are plain copies, in any GC array; a struct of regexes and immutable
  data converts to `immutable` as a value (no `pure` builder needed); `std.concurrency` passes an `immutable Regex`
  (the `immutable` class box of the 0.2.0 README is no longer needed).
- `Regex.compile` stays `pure nothrow`, not `@nogc`: it allocates the handle's block. Matching, `MatchData`, `Matches`,
  `getErrorMessage` and `config` stay `@nogc nothrow`.
- A range (`matches`, `matchesLossy`) keeps a copy of its `Regex`: a range made from a regex that then goes out of
  scope still matches (before, the caller had to keep the regex alive).
- A copy of a `Regex` kept only in memory the GC does not scan does not keep the pattern alive (see OWNERSHIP.md).
- Tests (`PCRE2D_TestHooks`): `livePayloads()` counts the patterns not freed, `patternFreed(id)` tells a freed one. A
  test drops regexes moved by `~=`, `array`, a literal and `dup`, and checks each is freed once, and all of them.

## 0.2.0 (2026-12-01)

Breaking: the names of 0.1.0 and the `MatchData` tied to a `Regex` are removed.

- Removed the aliases `search`, `errorMessage`, `badUtfOffset`, `groupIndex` and `MatchData.create(re, ok)`; use
  `match`, `getErrorMessage`, `getStartchar`, `substringNumberFromName`, `createFromPattern`.
- Removed the calls without a regex (`match(text)`, `matches(text)`, `matchLossy(text)`, `matchesLossy(text)`): give
  the `Regex` to each call. `createFromPattern(re, ok)` now only sizes the ovector for `re`, as
  `pcre2_match_data_create_from_pattern` does; the scratch keeps no reference on `re` and serves any regex.
- `Regex` copies into and out of `const`, `immutable` and `shared` (copy constructors instead of the postblit), and
  `Regex.compile` is `pure`, so `immutable re = Regex.compile(...)` works: an immutable `Regex` is the way to give it to
  other threads. `std.concurrency` still cannot pass it (Phobos limits, see README).
- `getErrorMessage`, `config` and `libraryHasJit` are `pure` (`pcre2_get_error_message` and `pcre2_config` only read
  constant tables), so a `pure` builder of a struct holding regexes can tell its errors.
- `@safe` under `-preview=dip1000`: `Matches.empty`, `front` and `popFront` are `scope`, the subject of `match` /
  `matchLossy` is `scope` and of `matches` / `matchesLossy` `return scope`, the buffer of `getErrorMessage` `return
  scope`. A range is walked and a stack buffer is matched from `@safe` code; a range still cannot outlive its
  `MatchData` or its subject.
- `matchLossy` / `matchesLossy` no longer call the UTF check of PCRE2. They see themselves whether the surrogates of the
  readable part are paired (by blocks of 16 units, only blocks with a surrogate unit by unit) and match the text as it
  is, or the repaired copy, both unchecked. On a 100-unit line, M1: with emoji 57 → 39 ns, with a lone surrogate
  119 → 71 ns; 880k units with one lone surrogate 0.91 → 0.54 ms (the copy used to be checked a second time).
  Without `Flags.utf` nothing is repaired (a surrogate is a unit), as before; `Flags.matchInvalidUtf` keeps PCRE2's rule.
- Tests: the fast path of `matchLossy` / `matchesLossy` is now pinned. The `unittest` configuration of this package
  sets the version `PCRE2D_TestHooks`, under which `MatchData.utfChecks` counts the calls where PCRE2 validated the
  subject and `MatchData.repairs` the repaired copies; a dependent's build, unittest or not, has neither. Tests check
  that no text is checked by PCRE2 in the Lossy functions and that only a lone surrogate in the readable part makes a
  copy (pairs across blocks and across the start of the readable part included). Closes the known issue of 0.1.2.

## 0.1.3 (2026-11-25)

- `MatchData` that is not tied to a `Regex`: `MatchData.create(ok)` / `create(ovectorGroups, ok)` (`ok` last, as in the other `create`s), then
  `match(re, text)`, `matches(re, text)`, `matchLossy(re, text)`, `matchesLossy(re, text)`. One per thread is enough for any
  number of regexes: the limits of `re` are applied per call, the ovector grows when `re` has more groups, the JIT stack
  is made at the first JIT pattern. A range ends with `error` if another regex is used meanwhile. The old calls
  (`createFromPattern`, `match(text)`, ...) are unchanged. `MatchData.valid` now means "has storage".

## 0.1.2 (2026-11-25)

- `matchLossy` / `matchesLossy`: a text without any surrogate unit is matched without the UTF check (through
  `pcre2_jit_match` for a JIT-compiled pattern). Results are the same; short valid texts match much faster.
  The text is scanned for surrogates only from where PCRE2 can read it (`start` minus the longest look-behind).
  So a lone surrogate lying before that part of the text is neither seen nor repaired: PCRE2 does not read it either,
  and the result does not change.

Known issues (closed in 0.2.0):

- Nothing in the tests shows that the fast path of `matchLossy` / `matchesLossy` is really taken: the tests compare
  answers only, so a change that validates every text again would pass them and lose the speed-up silently.
  Deferred: it needs a hook in the library for the unittest build or a benchmark kept outside the test run.

## 0.1.1 (2026-11-25)

- `Regex.this(this)`, `Regex.~this()` and `MatchData.~this()` are `pure nothrow @nogc`: `pure` code (constructors, `dup`)
  can hold a `Regex` by value, so dependents can drop class wrappers around it. Dependents that rely on this should require `~>0.1.1`: `~>0.1.0` also accepts 0.1.0, which has no `pure`.
- Names follow the C functions: `match` (was `search`), `getErrorMessage`, `getStartchar`, `substringNumberFromName`,
  `createFromPattern`, `config(ConfigWhat)`; the old names stay as aliases.
- New `MatchData.matchLossy` and `matchesLossy`: lone surrogates are read as U+FFFD, offsets stay those of the subject.
- New `MatchStatus.badOffset` (start past the end or inside a surrogate pair; both used to come back as `error`, and with
  `noUtfCheck` the pair case went unchecked); invalid `Regex`/`MatchData` return error values
  instead of dereferencing null; a `matchesLossy` range ends with `error` if its buffer was rewritten.
- `build.sh` copes with spaces in the path and rebuilds when sljit sources change; the C types are no longer re-exported
  from `import pcre2;`.
- New `Regex.id`: process-unique number of a compiled pattern.
- New `Flags.ucp` (PCRE2_UCP) and `Flags.matchInvalidUtf` (PCRE2_MATCH_INVALID_UTF).
- Fix: stepping over an empty match no longer skips a valid character after a lone high surrogate.
- Documented: `matches()` returns an empty range with `status == badUtf` before any element; limits behaviour.

## 0.1.0

- First version: PCRE2 10.49, 16-bit, `@nogc nothrow`.

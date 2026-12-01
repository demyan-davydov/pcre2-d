# pcre2 (pcre2-d)

D binding for [PCRE2](https://github.com/PCRE2Project/pcre2): the **16-bit** library only, so patterns and
subjects are UTF-16 (`wchar`) and all positions are UTF-16 code unit offsets. The API is `nothrow`, and all of it but
`Regex.compile` is `@nogc` (compile puts the handle of the pattern on the GC heap; matching allocates nothing there).
`@safe` code under `-preview=dip1000` can use it: a subject on the stack is matched, a range is walked, and a range
cannot outlive its `MatchData` or its subject. `compile`, `getErrorMessage` and `config` are `pure`.
PCRE2 is bundled and compiled on your machine; nothing is downloaded at build time.

- **Bundled engine:** PCRE2 **10.49**, see [VENDOR.md](VENDOR.md)
- **Built with:** Unicode support, newline = LF, JIT where sljit supports the CPU (macOS arm64/x64, Linux, Windows);
  at runtime `Regex` falls back to the interpreter if JIT compilation is unavailable or fails.
- **License:** this binding BSD-3-Clause ([LICENSE](LICENSE)). PCRE2 is BSD-3-Clause (with an exception for
  certain binary redistributions), its JIT (sljit) is BSD-2-Clause; both licence files are in `vendor/pcre2/`.
  Keep them with any binary distribution notices as the licences require.

## Use

```sdl
dependency "pcre2" path="path/to/pcre2-d"
```

```d
import pcre2;

CompileError err;
auto re = Regex.compile(`(?<key>\w+)=(\d+)`w, Flags.utf | Flags.caseless, err);
if (!re.valid) { /* err.code, err.offset (code units in the pattern); getErrorMessage(err.code, buf) */ }

bool ok;
auto md = MatchData.create(ok);                         // one per thread, for any regex: reuse it
for (auto m = md.matches(re, "a=1 B=22"w); !m.empty; m.popFront())
{
    auto whole = m.front;                    // Capture{begin, end, participated}
    auto value = md.group(2);
// md.match(re, text) is pcre2_match; matchLossy / matchesLossy read lone surrogates as U+FFFD (see below)
}
immutable forThreads = Regex.compile(`ERROR`w, Flags.utf, err); // compile is pure: immutable at once, for any thread
// MatchStatus: match, noMatch, matchLimit, depthLimit, heapLimit, jitStackLimit, badUtf, error, badOffset
```

- `Flags`: `caseless dotAll multiline dollarEndOnly utf noUtfCheck noJit ucp matchInvalidUtf`. `Limits{match, depth, heap}` bound the work;
  a catastrophic pattern returns `MatchStatus.matchLimit`, never hangs.
- A group that did not participate has `participated == false`; an empty one has `participated == true`, `begin == end`.
- Semantics (pinned by `tests/semantics.d`): `\d \w \s \b` are ASCII (no UCP); `caseless` uses Unicode simple case folding
  in UTF mode; `.` is any character except `\n`; `$` only at the very end with `dollarEndOnly` (unless `multiline`);
  lookahead, lazy quantifiers, named groups work; a lone surrogate gives `MatchStatus.badUtf` (offset via `getStartchar`)
  unless `noUtfCheck` is set (then the caller guarantees valid UTF-16).
- With JIT, matching uses `pcre2_match` (validates UTF, runs JIT code) normally and `pcre2_jit_match` when UTF checking is
  skipped (`noUtfCheck`, and for follow-up matches inside `matches`, which validates only once to stay O(n)).
- `Flags.ucp` makes `\d \w \s \b` Unicode-aware (needs `utf`). `Flags.matchInvalidUtf` (PCRE2_MATCH_INVALID_UTF) matches
  subjects with lone surrogates instead of returning `badUtf`; offsets stay in units of the original subject, and
  matching then always goes through `pcre2_match` (no `pcre2_jit_match`).
- `MatchData.matches` runs the first search inside the call: for an invalid subject the range comes back **empty**
  with `status == MatchStatus.badUtf` before any element; the same holds for limit stops (`status` tells which).
- `Regex.id` is a process-unique number of a compiled pattern (copies share it), usable as a key for a per-thread
  cache of `MatchData`. `Regex.compile` is `pure`, and `MatchData`'s destructor too, so `pure` code can make and hold
  them.
- **A `Regex` is a handle the GC owns.** It holds an immutable pointer to the compiled pattern and nothing else: no
  copy constructor, no destructor, no reference count. The GC frees the pattern (its PCRE2 and JIT code) when no copy
  of the handle is left. So it is a plain value of any qualifier: `immutable re = Regex.compile(...)`, `const`,
  `shared`, back again, in any GC array, through `std.concurrency` (`tid.send(re)` of an `immutable Regex`). A struct
  holding regexes and other immutable data converts the same way:
  ```d
  struct Compiled { Regex regex; Regex interpreted; }
  immutable Compiled c = Compiled(Regex.compile(...), ...);   // no cast, no pure builder needed
  ```
  `immutable` is the way to give a regex to other threads (it converts to the `const` the matching calls take). A
  range keeps a copy of its regex, so the pattern lives as long as the range. A copy kept only in memory the GC does
  not scan (a malloc'd block) does not keep the pattern alive: register that memory with `GC.addRange`, or keep
  another copy where the GC sees it. Until 0.2.0 `Regex` was reference counted; 0.2.0 counted by copy constructors,
  which druntime does not call when it moves the elements of a GC array (while it finalizes the old block), so a
  `Regex` in a GC array was freed too early or never.
- **Names** follow the C functions without the `pcre2_` prefix: `match`, `getErrorMessage`, `getStartchar`,
  `substringNumberFromName`, `createFromPattern`, `config`. Extras built on them add a suffix (`matchLossy`,
  `matchesLossy`). The names of 0.1.0 (`search`, `errorMessage`, `badUtfOffset`, `groupIndex`) are gone since 0.2.0.
- **One `MatchData` per thread, for any number of regexes.** `MatchData.create(ok)` (or `create(groups, ok)`; default 16
  groups to start with; `createFromPattern(re, ok)` sizes it for `re`, as `pcre2_match_data_create_from_pattern`
  does) makes a scratch that is not tied to a `Regex`; give the regex to each call:
  `md.match(re, text)`, `md.matches(re, text)`, `md.matchLossy(re, text)`, `md.matchesLossy(re, text)`. Before a call it
  takes the limits of `re`, grows its ovector if `re` has more groups, and makes the JIT stack when the first JIT
  pattern comes. Switching regexes costs a few stores, so no cache of scratches is needed. The `Regex` must stay alive
  while a range over it is used (the `MatchData` keeps no reference; the groups are plain offsets); a range ends with
  `MatchStatus.error` if another regex is used with the same `MatchData` meanwhile. (The calls without a regex,
  `md.match(text)` and the like, are gone since 0.2.0.)
- `matchLossy` / `matchesLossy`: like `match` / `matches`, but a lone surrogate is read as U+FFFD, an ordinary character
  (`.` and `[^a]` take it). The text is copied only if it is not valid UTF-16, into a buffer kept in the `MatchData`
  (still `@nogc`); offsets are those of your text. Use `Flags.matchInvalidUtf` instead for PCRE2's own rule, where an
  invalid unit matches nothing (but it rescans the subject at each match). The repair buffer is rewritten by every
  Lossy call on the same `MatchData`; a `matchesLossy` range notices that and ends with `MatchStatus.error`. The Lossy
  functions validate the text even for a regex compiled with `noUtfCheck`.
- UTF check and speed: with `Flags.noUtfCheck`, `match` skips the validity check of PCRE2 (and uses `pcre2_jit_match`
  for a JIT-compiled pattern). `matchLossy` / `matchesLossy` validate by design, but by themselves, never by the
  check of PCRE2: a branch-free pass looks for any surrogate unit; a text with none (the common case) is matched at
  once, a text with some is looked at by blocks of 16 units, only the blocks with a surrogate unit by unit. Paired
  surrogates only: matched as it is; a lone one: the repaired copy, valid by construction, is matched. Either way
  through `pcre2_jit_match` for a JIT-compiled pattern. On short log messages the PCRE2 check is more than half of the
  cost of a simple match (about 15 ns of a match against 50 of the checked one, for 100 units).
- `badOffset`: `start` is past the end of the subject or inside a surrogate pair. An invalid `Regex` / `MatchData` gives
  `error` / 0 values instead of crashing.
- Ownership and threading: [OWNERSHIP.md](OWNERSHIP.md). `Regex` is shared, immutable and owned by the GC; `MatchData`
  is per thread.

## Limits and runaway patterns

`Limits.match` is PCRE2's match limit and is honoured by the JIT as well (see the PCRE2 documentation for what is counted);
`Limits.depth` and `Limits.heap` are documented by PCRE2 for the interpreter. When a
limit is hit the match call returns `matchLimit` / `depthLimit` / `heapLimit` (`jitStackLimit` if the JIT stack of
1 MiB runs out) as a `MatchStatus` value, with no exception and no hang; there is no partial result. `(a+)+b` on 5000
`a` followed by `!b` ends this way (pinned in `tests/semantics.d`). For `Matches` the status is in `Matches.status` once the range ends.

## Build options (chosen by the dependent at build time)

Environment variables read by `scripts/build.sh` / `build.ps1` (part of the rebuild stamp, so changing one rebuilds):

| Variable | Values | Default |
|---|---|---|
| `PCRE2_JIT` | `auto`, `on`, `off` | `auto` |
| `PCRE2_NEWLINE` | `LF CR CRLF ANY ANYCRLF NUL` | `LF` |
| `PCRE2_MATCH_LIMIT` | number | upstream 10000000 |
| `PCRE2_EXTRA_CFLAGS` | C flags | none |

`CC`, `AR`, `CFLAGS` are honored. DUB configurations: `static` (default), `static-nojit` (no JIT in the library),
`library` (compiles the D binding, for CI), `unittest`. Use `subConfiguration "pcre2" "static-nojit"` to pick one.
After changing options, a dependent may need `dub build --force` to relink.

## Platforms

| Platform | Status |
|---|---|
| macOS arm64 (ldc 1.43, `dub test`, JIT on and `PCRE2_JIT=off`, optimized) | verified (local and CI) |
| macOS x86_64, Linux x86_64, Linux arm64 (ldc-latest, same three runs) | verified in CI |
| Windows x86_64 (MSVC, ldc-latest, `dub test` with JIT) | verified in CI; interpreter-only run not done |

macOS hardened runtime: JIT maps writable+executable memory. A notarized app with the hardened runtime needs the
`com.apple.security.cs.allow-jit` entitlement, otherwise `jit_compile` fails and `Regex` silently uses the interpreter
(`re.jitEnabled == false`), which is slower but correct.

Requirements: DUB, a D compiler (ldc2 tested), a C compiler (`cc`; MSVC on Windows). No CMake.
Tests: `dub test --compiler=ldc2` (`tests/basics.d`: a table of everyday expressions; `tests/semantics.d`: the pinned semantics and the API).

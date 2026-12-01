/// Thin @nogc nothrow wrapper over the 16-bit PCRE2 library.
///
/// * `Regex`: compiled pattern, reference counted (atomically), immutable after `compile`,
///   safe to copy to and use from many threads at once.
/// * `MatchData`: per-thread scratch (ovector, match context, JIT stack). Not thread safe,
///   not copyable; matching with it allocates nothing on the GC heap and takes no lock.
/// All inputs are `const(wchar)[]` (UTF-16 code units) and all outputs are offsets / slices
/// of the caller's data or of caller-provided buffers. Nothing here uses the GC.
module pcre2.regex;

import core.atomic : atomicFetchAdd, atomicFetchSub;
import core.stdc.stdlib : free, malloc;
import pcre2.c_api;

/// Compile-time options (bit flags).
enum Flags : uint
{
    none = 0,
    caseless = 1 << 0, /// Unicode simple case folding in UTF mode
    dotAll = 1 << 1, /// `.` also matches `\n`
    multiline = 1 << 2, /// `^`/`$` match at line boundaries
    dollarEndOnly = 1 << 3, /// `$` matches only at the very end (unless multiline)
    utf = 1 << 4, /// treat pattern and subject as UTF-16 (surrogate pairs, Unicode case folding)
    noUtfCheck = 1 << 5, /// caller guarantees valid UTF-16 subjects: skip the validity check
    // (`match` then uses `pcre2_jit_match` with JIT; `matchLossy` still validates texts that have surrogates)
    noJit = 1 << 6, /// do not JIT compile even if the library supports it
    /// Unicode properties for `\d \w \s \b` and POSIX classes (PCRE2_UCP).
    ucp = 1 << 7,
    /// A subject with invalid UTF-16 (a lone surrogate) is matched instead of failing with
    /// `MatchStatus.badUtf`: the invalid units simply never match a character. Requires `utf`.
    /// Offsets stay in code units of the original subject. `noUtfCheck` is then irrelevant, and
    /// matching always goes through `pcre2_match`, which scans the subject for invalid units on every
    /// call: iterating a long subject with many matches costs O(length) per match. For that, or if you
    /// want the units read as U+FFFD, use `MatchData.matchLossy` / `matchesLossy` instead.
    matchInvalidUtf = 1 << 8,
}

/// Resource limits applied to every match; a runaway pattern ends with `MatchStatus.matchLimit` etc.
struct Limits
{
    uint match = 10_000_000; /// backtracking steps (also honoured by JIT)
    uint depth = 10_000_000; /// nested backtrack depth (interpreter only)
    uint heap = 20_000_000; /// KiB of heap for the interpreter's backtrack frames
}

/// Result of a match attempt.
enum MatchStatus : ubyte
{
    match, /// matched; groups are available in `MatchData`
    noMatch,
    matchLimit, /// `Limits.match` exceeded
    depthLimit,
    heapLimit,
    jitStackLimit, /// the JIT stack ran out
    badUtf, /// subject is not valid UTF-16 (e.g. a lone surrogate); see `MatchData.getStartchar`
    error, /// anything else; see `MatchData.errorCode`
    badOffset, /// `start` is past the end of the subject, or inside a surrogate pair (PCRE2_ERROR_BADOFFSET / BADUTFOFFSET)
}

/// Half-open range of UTF-16 code unit offsets. `participated == false`: the group did not take part
/// in the match (distinct from an empty group, which has `participated == true` and `begin == end`).
struct Capture
{
    size_t begin;
    size_t end;
    bool participated;
    @property size_t length() const pure nothrow @nogc @safe { return end - begin; }
}

/// Failure of `Regex.compile`; `offset` is the code unit offset in the pattern.
struct CompileError
{
    int code;
    size_t offset;
}

/// Writes the PCRE2 message for `code` into `buf` (ASCII narrowed to char) and returns the used slice.
/// (`pcre2_get_error_message`)
const(char)[] getErrorMessage(int code, return scope char[] buf) pure nothrow @nogc @trusted
{
    wchar[256] tmp = void;
    const n = pcre2_get_error_message_16(code, tmp.ptr, tmp.length);
    if (n < 0)
        return null;
    size_t i = 0;
    for (; i < n && i < buf.length; ++i)
        buf[i] = tmp[i] < 0x80 ? cast(char) tmp[i] : '?';
    return buf[0 .. i];
}

/// What `config` asks about the linked PCRE2 library (`PCRE2_CONFIG_*`).
enum ConfigWhat : uint
{
    jit = PCRE2_CONFIG_JIT, /// 1 if built with the JIT compiler
    newline = PCRE2_CONFIG_NEWLINE, /// the default newline convention (a `PCRE2_NEWLINE_*` value)
    unicode = PCRE2_CONFIG_UNICODE, /// 1 if built with Unicode support
}

/// Value of a numeric build-time option of the linked library, or -1 on error (`pcre2_config`).
int config(ConfigWhat what) pure nothrow @nogc @trusted
{
    int v;
    return pcre2_config_16(what, &v) == 0 ? v : -1;
}

/// True if the linked PCRE2 was built with the JIT compiler (`config(ConfigWhat.jit) == 1`).
bool libraryHasJit() pure nothrow @nogc @trusted
{
    return config(ConfigWhat.jit) == 1;
}

private shared size_t lastRegexId;

private struct Payload
{
    shared size_t refs;
    size_t id; // unique per compiled Regex in this process, never 0
    pcre2_code_16* code;
    uint options; // compile options incl. flags (UTF etc.)
    bool noUtfCheck;
    bool jit;
    uint captureCount;
    uint maxLookbehind; // characters (a `\b` counts one): how far before `start` a match can read
    Limits limits;
    uint nameCount;
    uint nameEntrySize;
    const(wchar)* nameTable;
}

// The reference counting, the C free functions and `free` are not `pure`, but a compiled `Regex` is
// immutable and its sharing is not observable through the type system, so `this(this)` and `~this()`
// are declared `pure` by casting these helpers to `pure` function types. This lets `pure` code
// (constructors, `dup`) hold a `Regex` by value.
private void retainPayload(Payload* pl) nothrow @nogc @trusted
{
    atomicFetchAdd(pl.refs, 1);
}

private void releasePayload(Payload* pl) nothrow @nogc @trusted
{
    if (atomicFetchSub(pl.refs, 1) == 1)
    {
        pcre2_code_free_16(pl.code);
        free(pl);
    }
}

private alias PurePayloadFn = void function(Payload*) pure nothrow @nogc;
private alias PureMatchDataFn = void function(MatchData*) pure nothrow @nogc;
private alias PureCompileFn = Regex function(const(wchar)[], Flags, out CompileError, Limits) pure nothrow @nogc;

// The type a `Regex` holds its payload by: declared without a body, so the compiler sees no fields behind the
// pointer. A `pure` copy constructor or `compile` then counts as making a unique value, which converts to
// `immutable` or `shared`; through a `Payload*` the compiler would see the pointers inside and refuse.
private struct PayloadHandle;

/// Compiled pattern. Copying shares the compiled code (atomic refcount).
struct Regex
{
    private PayloadHandle* h;

    private inout(Payload)* p() inout pure nothrow @nogc @trusted { return cast(inout(Payload)*) h; }

    /// Compiles `pattern`. On failure returns an empty `Regex` (`!re.valid`) and fills `err`.
    /// It is `pure` (the allocations and the process-unique `id` are not observable through the type system, as
    /// with the copies), so its result converts to `immutable` at once: `immutable re = Regex.compile(...)`.
    static Regex compile(const(wchar)[] pattern, Flags flags, out CompileError err,
        Limits limits = Limits.init) pure nothrow @nogc @trusted
    {
        return (cast(PureCompileFn) &compileImpure)(pattern, flags, err, limits);
    }

    private static Regex compileImpure(const(wchar)[] pattern, Flags flags, out CompileError err,
        Limits limits) nothrow @nogc @trusted
    {
        uint opts = 0;
        if (flags & Flags.caseless) opts |= PCRE2_CASELESS;
        if (flags & Flags.dotAll) opts |= PCRE2_DOTALL;
        if (flags & Flags.multiline) opts |= PCRE2_MULTILINE;
        if (flags & Flags.dollarEndOnly) opts |= PCRE2_DOLLAR_ENDONLY;
        if (flags & Flags.utf) opts |= PCRE2_UTF;
        if (flags & Flags.ucp) opts |= PCRE2_UCP;
        if (flags & Flags.matchInvalidUtf) opts |= PCRE2_MATCH_INVALID_UTF;
        int ec;
        size_t eo;
        // a null pointer with length 0 is invalid for PCRE2; use an empty literal
        static immutable wchar[1] nul = [0];
        auto code = pcre2_compile_16(pattern.length ? pattern.ptr : nul.ptr, pattern.length, opts, &ec, &eo, null);
        if (code is null)
        {
            err = CompileError(ec, eo);
            return Regex.init;
        }
        auto pl = cast(Payload*) malloc(Payload.sizeof);
        if (pl is null)
        {
            pcre2_code_free_16(code);
            err = CompileError(PCRE2_ERROR_NOMEMORY, 0);
            return Regex.init;
        }
        *pl = Payload.init;
        pl.refs = 1;
        pl.id = atomicFetchAdd(lastRegexId, 1) + 1;
        pl.code = code;
        pl.options = opts;
        pl.noUtfCheck = (flags & Flags.noUtfCheck) != 0;
        pl.limits = limits;
        pcre2_pattern_info_16(code, PCRE2_INFO_CAPTURECOUNT, &pl.captureCount);
        // if it cannot be asked, assume the longest: the Lossy functions then scan the whole text
        if (pcre2_pattern_info_16(code, PCRE2_INFO_MAXLOOKBEHIND, &pl.maxLookbehind) != 0)
            pl.maxLookbehind = uint.max / 4;
        pcre2_pattern_info_16(code, PCRE2_INFO_NAMECOUNT, &pl.nameCount);
        pcre2_pattern_info_16(code, PCRE2_INFO_NAMEENTRYSIZE, &pl.nameEntrySize);
        pcre2_pattern_info_16(code, PCRE2_INFO_NAMETABLE, &pl.nameTable);
        if (!(flags & Flags.noJit) && libraryHasJit())
            pl.jit = pcre2_jit_compile_16(code, PCRE2_JIT_COMPLETE) == 0; // else: interpreter fallback
        Regex r;
        r.h = cast(PayloadHandle*) pl;
        return r;
    }

    /// Copies share the payload, whatever the qualifiers of the source and of the copy: the payload is not changed
    /// after `compile` but for its atomic count of references, so a mutable, const, immutable or shared `Regex` all
    /// denote the same immutable pattern. `immutable` is the one to give to other threads (it is implicitly shared
    /// and converts to the `const` the matching calls take); `shared` copies are allowed for completeness.
    /// The constructors differ by the source only: being `pure`, each makes a copy of any qualifier.
    this(ref return scope const Regex rhs) pure nothrow @nogc @trusted
    {
        h = cast(PayloadHandle*) retained(rhs.p);
    }
    /// ditto
    this(ref return scope immutable Regex rhs) pure nothrow @nogc @trusted
    {
        h = cast(PayloadHandle*) retained(rhs.p);
    }
    /// ditto
    this(ref return scope const shared Regex rhs) pure nothrow @nogc @trusted
    {
        h = cast(PayloadHandle*) retained(cast(const(Payload)*) rhs.h);
    }

    /// Assignment from a `Regex` of any qualifier (the generated one would take only a mutable source).
    ref Regex opAssign(Regex rhs) return pure nothrow @nogc @trusted
    {
        auto old = h;
        h = rhs.h;
        rhs.h = old; // the destructor of `rhs` releases the old pattern
        return this;
    }
    /// ditto
    ref Regex opAssign(ref return scope const Regex rhs) return pure nothrow @nogc @trusted
    {
        return replacedBy(rhs.p);
    }
    /// ditto
    ref Regex opAssign(ref return scope immutable Regex rhs) return pure nothrow @nogc @trusted
    {
        return replacedBy(rhs.p);
    }
    /// ditto
    ref Regex opAssign(ref return scope const shared Regex rhs) return pure nothrow @nogc @trusted
    {
        return replacedBy(cast(const(Payload)*) rhs.h);
    }

    // Takes a reference on `pl` before it drops the old one, so assigning a `Regex` to itself is safe
    private ref Regex replacedBy(const(Payload)* pl) return pure nothrow @nogc @trusted
    {
        auto old = h;
        h = cast(PayloadHandle*) retained(pl);
        if (old) (cast(PurePayloadFn) &releasePayload)(cast(Payload*) old);
        return this;
    }

    private static Payload* retained(const(Payload)* pl) pure nothrow @nogc @trusted
    {
        auto mutable = cast(Payload*) pl;
        if (mutable) (cast(PurePayloadFn) &retainPayload)(mutable);
        return mutable;
    }

    ~this() pure nothrow @nogc @trusted
    {
        if (h) (cast(PurePayloadFn) &releasePayload)(cast(Payload*) h);
        h = null;
    }

    /// Process-unique number of the compiled pattern (copies share it; never 0, 0 if `!valid`).
    /// Handy as a key for a per-thread cache of `MatchData`.
    @property size_t id() const pure nothrow @nogc @safe { return p ? p.id : 0; }

    @property bool valid() const pure nothrow @nogc @safe { return p !is null; }
    /// True if matching runs JIT compiled code (false: interpreter).
    @property bool jitEnabled() const pure nothrow @nogc @safe { return p !is null && p.jit; }
    /// Number of capture groups, not counting the whole match (group 0).
    @property uint captureCount() const pure nothrow @nogc @safe { return p ? p.captureCount : 0; }

    /// Number of the first group with this name, or -1. `name` is compared as UTF-16 code units.
    /// (`pcre2_substring_number_from_name`)
    int substringNumberFromName(const(wchar)[] name) const nothrow @nogc @trusted
    {
        if (p is null) return -1;
        const(wchar)* e = p.nameTable;
        foreach (_; 0 .. p.nameCount)
        {
            const(wchar)* n = e + 1;
            size_t i = 0;
            while (i < name.length && n[i] == name[i]) ++i;
            if (i == name.length && n[i] == 0)
                return e[0];
            e += p.nameEntrySize;
        }
        return -1;
    }

    /// Number of named groups, and the i-th (in table order, i.e. sorted by name) name / group number.
    @property uint namedGroupCount() const pure nothrow @nogc @safe { return p ? p.nameCount : 0; }

    /// Name of the i-th named group as a slice of the compiled pattern's table (valid while a copy of
    /// the `Regex` lives), and its group number via `number`.
    const(wchar)[] namedGroup(uint i, out uint number) const nothrow @nogc @trusted
    {
        number = 0;
        if (p is null || i >= p.nameCount)
            return null;
        const(wchar)* e = p.nameTable + cast(size_t) i * p.nameEntrySize;
        number = e[0];
        size_t n = 0;
        while (e[1 + n]) ++n;
        return e[1 .. 1 + n];
    }

    private inout(Payload)* payload() inout pure nothrow @nogc @safe { return p; }
}

/// Matching scratch of one thread: match data (the ovector), match context and, for JIT patterns, a JIT stack.
/// Creating it is the expensive part of matching, so keep one per thread and reuse it.
///
/// It is not tied to a `Regex`: make it by `MatchData.create(ok)` (or `create(groups, ok)`, or `createFromPattern(re,
/// ok)` to size it for `re`) and give the `Regex` to each call: `md.match(re, text)`. One `MatchData` serves every
/// `Regex` of the thread: before a call it takes the limits of `re` and grows its ovector if `re` has more groups.
///
/// The results (`group`, `groupCount`) are those of the last call. The `Regex` must stay alive while a range over
/// it is used; it need not live between calls (the `MatchData` keeps no reference).
///
/// The ovector only grows: a scratch that met a regex with many groups keeps that size (16 bytes per group, at most
/// about 1 MB) for its whole life. The groups belong to the last call: a range's `front` shows the current match
/// only until the same `MatchData` is used for another match.
struct MatchData
{
    private
    {
        pcre2_match_data_16* md;
        pcre2_match_context_16* mc;
        pcre2_jit_stack_16* stack; // made when a JIT-compiled pattern is first used
        uint ovCap; // groups (pairs) that `md` can hold
        // what is known of the regex of the last call (copied, so nothing here points into a Regex)
        size_t curId; // 0: none yet
        const(pcre2_code_16)* curCode;
        uint curOptions;
        bool curNoUtfCheck;
        bool curJit;
        uint curCaptures;
        uint curMaxLookbehind;
        size_t useGen; // bumped when the regex or the ovector changes: a range made before it is stale
        int rc; // last pcre2_match result (> 0: matched, count of groups incl. 0)
        int err; // last error code (< 0), 0 if none
        size_t* ov;
        wchar* fixBuf; // repaired copy of a subject for the Lossy functions (malloc'd, reused)
        size_t fixCap;
        size_t fixGen; // bumped every time the repair buffer is rewritten; ranges over it check it
    }

    version (PCRE2D_TestHooks)
    {
        /// Test only: calls where PCRE2 validated the subject as UTF-16. The tests read it to see that the fast
        /// path of `matchLossy` / `matchesLossy` (no check for a text without surrogates) is taken, which their
        /// answers alone cannot show. Only the `unittest` configuration of this package sets `PCRE2D_TestHooks`:
        /// a dependent's build, unittest or not, has neither the field nor the count.
        size_t utfChecks;
        /// Test only, as `utfChecks`: texts copied with their lone surrogates read as U+FFFD by the Lossy functions.
        size_t repairs;
    }

    @disable this(this);

    /// Creates a scratch with room for 16 groups (the ovector grows by itself when a `Regex` with more
    /// groups is used). `ok` is false on out-of-memory. As in every `create`, `ok` comes last.
    static MatchData create(out bool ok) nothrow @nogc @trusted
    {
        return create(16, ok);
    }

    /// Creates a scratch whose ovector holds `ovectorGroups` groups (group 0 included).
    static MatchData create(uint ovectorGroups, out bool ok) nothrow @nogc @trusted
    {
        MatchData m;
        ok = false;
        if (ovectorGroups == 0)
            ovectorGroups = 1;
        m.md = pcre2_match_data_create_16(ovectorGroups, null);
        m.mc = pcre2_match_context_create_16(null);
        if (m.md is null || m.mc is null) { m.release(); return m; }
        m.ovCap = ovectorGroups;
        m.ov = pcre2_get_ovector_pointer_16(m.md);
        ok = true;
        return m;
    }

    /// Creates a scratch whose ovector holds the groups of `re`, as `pcre2_match_data_create_from_pattern` does: it
    /// only sizes the scratch, which then serves any `Regex` like one from `create`. `ok` is false if `re` is not
    /// valid or on out-of-memory.
    static MatchData createFromPattern(ref const Regex re, out bool ok) nothrow @nogc @trusted
    {
        if (!re.valid)
        {
            ok = false;
            return MatchData.init;
        }
        return create(re.captureCount + 1, ok);
    }

    ~this() pure nothrow @nogc @trusted
    {
        (cast(PureMatchDataFn) &destroyMatchData)(&this);
    }

    private static void destroyMatchData(MatchData* m) nothrow @nogc @trusted
    {
        m.release();
    }

    private void release() nothrow @nogc @trusted
    {
        if (stack) pcre2_jit_stack_free_16(stack);
        if (mc) pcre2_match_context_free_16(mc);
        if (md) pcre2_match_data_free_16(md);
        if (fixBuf) free(fixBuf);
        stack = null; mc = null; md = null; fixBuf = null; fixCap = 0; ov = null; ovCap = 0;
    }

    /// True if the scratch exists (not a default-constructed or failed one).
    @property bool valid() const pure nothrow @nogc @safe { return md !is null; }

    // Makes `p` the regex of the next call: its limits go into the match context, the ovector grows if needed, the
    // JIT stack is made for the first JIT pattern. Cheap when `p` is the regex of the last call. Returns 0 or a
    // PCRE2 error code.
    private int usePayload(Payload* p) nothrow @nogc @trusted
    {
        if (md is null || p is null)
            return PCRE2_ERROR_NULL;
        if (p.id == curId)
            return 0;
        if (p.captureCount + 1 > ovCap)
        {
            auto bigger = pcre2_match_data_create_16(p.captureCount + 1, null);
            if (bigger is null)
                return PCRE2_ERROR_NOMEMORY;
            pcre2_match_data_free_16(md);
            md = bigger;
            ovCap = p.captureCount + 1;
            ov = pcre2_get_ovector_pointer_16(md);
            rc = 0; // the groups of the earlier call are gone
        }
        if (p.jit && stack is null)
        {
            stack = pcre2_jit_stack_create_16(32 * 1024, 1024 * 1024, null);
            if (stack is null)
                return PCRE2_ERROR_NOMEMORY;
            pcre2_jit_stack_assign_16(mc, null, stack);
        }
        pcre2_set_match_limit_16(mc, p.limits.match);
        pcre2_set_depth_limit_16(mc, p.limits.depth);
        pcre2_set_heap_limit_16(mc, p.limits.heap);
        curId = p.id;
        curCode = p.code;
        curOptions = p.options;
        curNoUtfCheck = p.noUtfCheck;
        curJit = p.jit;
        curCaptures = p.captureCount;
        curMaxLookbehind = p.maxLookbehind;
        ++useGen;
        return 0;
    }

    // An invalid MatchData or Regex (or a failed `usePayload`): an error value instead of a null dereference
    private MatchStatus failedUse(int code) nothrow @nogc @safe
    {
        rc = 0;
        err = code;
        return MatchStatus.error;
    }

    /// Matches `subject` with `re` from code unit offset `start` (`pcre2_match`). Groups are then available.
    MatchStatus match(ref const Regex re, scope const(wchar)[] subject, size_t start = 0) nothrow @nogc @trusted
    {
        return matchWith(cast(Payload*) re.payload, subject, start);
    }

    private MatchStatus matchWith(Payload* p, const(wchar)[] subject, size_t start) nothrow @nogc @trusted
    {
        const used = usePayload(p);
        if (used != 0)
            return failedUse(used);
        return run(subject, start, (curNoUtfCheck && !(curOptions & PCRE2_MATCH_INVALID_UTF)) ? PCRE2_NO_UTF_CHECK : 0);
    }

    private MatchStatus run(const(wchar)[] subject, size_t start, uint opts) nothrow @nogc @trusted
    {
        static immutable wchar[1] nul = [0];
        auto s = subject.length ? subject.ptr : nul.ptr;
        // A start past the end, and (with the UTF check skipped, when PCRE2 does not look at `start`) one inside a
        // surrogate pair, are rejected here in O(1), as the checking path would.
        if (start > subject.length
            || ((opts & PCRE2_NO_UTF_CHECK) && (curOptions & PCRE2_UTF) && start > 0 && start < subject.length
                && subject[start] >= 0xDC00 && subject[start] <= 0xDFFF
                && subject[start - 1] >= 0xD800 && subject[start - 1] <= 0xDBFF))
        {
            rc = start > subject.length ? PCRE2_ERROR_BADOFFSET : PCRE2_ERROR_BADUTFOFFSET;
            err = rc;
            return MatchStatus.badOffset;
        }
        // pcre2_jit_match does no UTF validation, so it is only used when the check is skipped;
        // otherwise pcre2_match (which still runs the JIT code, after validating the subject).
        // (with PCRE2_MATCH_INVALID_UTF the subject is scanned inside the match: always pcre2_match)
        rc = (curJit && (opts & PCRE2_NO_UTF_CHECK) && !(curOptions & PCRE2_MATCH_INVALID_UTF))
            ? pcre2_jit_match_16(curCode, s, subject.length, start, opts, md, mc)
            : pcre2_match_16(curCode, s, subject.length, start, opts, md, mc);
        version (PCRE2D_TestHooks)
            if ((curOptions & PCRE2_UTF) && !(opts & PCRE2_NO_UTF_CHECK) && !(curOptions & PCRE2_MATCH_INVALID_UTF))
                ++utfChecks;
        err = 0;
        if (rc > 0 || rc == 0) // rc == 0: ovector too small, cannot happen (it holds the groups of the regex)
            return MatchStatus.match;
        err = rc;
        switch (rc)
        {
        case PCRE2_ERROR_NOMATCH: err = 0; return MatchStatus.noMatch;
        case PCRE2_ERROR_MATCHLIMIT: return MatchStatus.matchLimit;
        case PCRE2_ERROR_DEPTHLIMIT: return MatchStatus.depthLimit;
        case PCRE2_ERROR_HEAPLIMIT: return MatchStatus.heapLimit;
        case PCRE2_ERROR_JIT_STACKLIMIT: return MatchStatus.jitStackLimit;
        case PCRE2_ERROR_UTF16_ERR1: case PCRE2_ERROR_UTF16_ERR2: case PCRE2_ERROR_UTF16_ERR3:
            return MatchStatus.badUtf;
        case PCRE2_ERROR_BADOFFSET: case PCRE2_ERROR_BADUTFOFFSET:
            return MatchStatus.badOffset;
        default: return MatchStatus.error;
        }
    }

    /// PCRE2 error code of the last matching call (`match`, `matchLossy`, a step of a range), 0 if it did not fail.
    @property int errorCode() const pure nothrow @nogc @safe { return err; }

    /// After `MatchStatus.badUtf`: code unit offset of the offending unit (`pcre2_get_startchar`).
    @property size_t getStartchar() nothrow @nogc @trusted { return md ? pcre2_get_startchar_16(md) : 0; }

    /// Number of groups (including 0) the last call's regex has: `regex.captureCount + 1` (0 before the first call).
    @property uint groupCount() const pure nothrow @nogc @safe { return curId ? curCaptures + 1 : 0; }

    /// Group `i` of the last successful match. Out-of-range or non-participating: `participated == false`.
    Capture group(uint i) const pure nothrow @nogc @trusted
    {
        if (rc <= 0 || i > curCaptures || i >= cast(uint) rc)
            return Capture(0, 0, false);
        const b = ov[2 * i], e = ov[2 * i + 1];
        if (b == PCRE2_UNSET)
            return Capture(0, 0, false);
        return Capture(b, e, true);
    }

    /// Group by name; unknown name gives a non-participating capture.
    Capture group(ref const Regex re, const(wchar)[] name) const nothrow @nogc @trusted
    {
        const n = re.substringNumberFromName(name);
        return n < 0 ? Capture(0, 0, false) : group(cast(uint) n);
    }

    /// `match` that reads each lone surrogate of `subject` as U+FFFD (an ordinary character: `.` and `[^a]` take
    /// it, unlike with `Flags.matchInvalidUtf`, where an invalid unit matches nothing). The text is copied
    /// only if it is not valid UTF-16; the copy has the same length, so every offset is that of `subject`.
    /// Returns `MatchStatus.error` if the copy cannot be allocated. The copy lives in this `MatchData` until
    /// the next Lossy call. With `Flags.matchInvalidUtf` nothing is ever repaired (that flag already accepts
    /// the subject), and without `Flags.utf` a surrogate is a unit like any other. The UTF check of PCRE2 is never
    /// made: the binding sees itself whether the surrogates of the part PCRE2 can read are paired (a branch-free
    /// pass when there is none), matches the text as it is if they are, the repaired copy (valid by construction)
    /// if not, through `pcre2_jit_match` for a JIT-compiled pattern. So the text is validated even for a regex
    /// compiled with `noUtfCheck`, unlike `match`.
    MatchStatus matchLossy(ref const Regex re, scope const(wchar)[] subject, size_t start = 0) nothrow @nogc @trusted
    {
        return matchLossyWith(cast(Payload*) re.payload, subject, start);
    }

    private MatchStatus matchLossyWith(Payload* p, const(wchar)[] subject, size_t start) nothrow @nogc @trusted
    {
        const used = usePayload(p);
        if (used != 0)
            return failedUse(used);
        final switch (lossyPlan(subject, start))
        {
        case Lossy.asIs:
            return run(subject, start, PCRE2_NO_UTF_CHECK);
        case Lossy.byPcre2:
            return run(subject, start, 0);
        case Lossy.repair:
            const fixed = repaired(subject);
            if (fixed is null)
            {
                err = PCRE2_ERROR_NOMEMORY;
                return MatchStatus.error;
            }
            return run(fixed, start, PCRE2_NO_UTF_CHECK);
        }
    }

    /// `matches` that reads lone surrogates as U+FFFD, like `matchLossy`. The subject given to the range is
    /// the copy while one is needed. Another Lossy call on this `MatchData` rewrites that copy, so it ends the
    /// range at once: the range becomes empty with `status == MatchStatus.error` (never a stale read). `re` must
    /// stay alive while the range is used.
    Matches matchesLossy(ref const Regex re, return scope const(wchar)[] subject, size_t start = 0)
        return nothrow @nogc @trusted
    {
        return matchesLossyWith(cast(Payload*) re.payload, subject, start);
    }

    private Matches matchesLossyWith(Payload* p, const(wchar)[] subject, size_t start) return nothrow @nogc @trusted
    {
        const used = usePayload(p);
        if (used != 0)
            return failedRange(used);
        final switch (lossyPlan(subject, start))
        {
        case Lossy.asIs:
            auto r = Matches(&this, subject, start);
            r.skipCheck = true;
            r.advance();
            return r;
        case Lossy.byPcre2:
            return matchesWith(p, subject, start);
        case Lossy.repair:
            const fixed = repaired(subject);
            if (fixed is null)
                return failedRange(PCRE2_ERROR_NOMEMORY);
            auto r = Matches(&this, fixed, start);
            r.skipCheck = true; // valid by construction
            r.gen = fixGen;
            r.advance();
            return r;
        }
    }

    // How the Lossy functions match `subject` from `start`
    private enum Lossy
    {
        asIs, // valid UTF-16 where PCRE2 can read it, or no UTF at all: matched as it is, unchecked
        repair, // a lone surrogate where PCRE2 can read: the repaired copy is matched, unchecked
        byPcre2, // `Flags.matchInvalidUtf`: PCRE2 reads invalid units by its own rule
    }

    private Lossy lossyPlan(const(wchar)[] subject, size_t start) const pure nothrow @nogc @safe
    {
        if (curOptions & PCRE2_MATCH_INVALID_UTF)
            return Lossy.byPcre2;
        if (!(curOptions & PCRE2_UTF))
            return Lossy.asIs;
        const tail = readableTail(subject, start);
        if (!hasSurrogate(tail)) // the common case, a branch-free pass
            return Lossy.asIs;
        return hasLoneSurrogate(subject, subject.length - tail.length) ? Lossy.repair : Lossy.asIs;
    }

    // The part of `subject` a match from `start` can read: PCRE2 looks back at most `curMaxLookbehind` characters
    // (two code units each at most) from `start`, and what is before that is never read nor validated. Two more
    // units are scanned as a margin (a multiline `^` may look at the previous character, which the look-behind
    // count of PCRE2 is not documented to include). This holds also for `start >= subject.length`, where a match
    // at the end can still look back.
    private const(wchar)[] readableTail(const(wchar)[] subject, size_t start) const pure nothrow @nogc @trusted
    {
        const end = start < subject.length ? start : subject.length;
        const back = cast(size_t) curMaxLookbehind * 2 + 2;
        return subject[(end > back ? end - back : 0) .. $];
    }

    // An empty range that says why
    private Matches failedRange(int code) return nothrow @nogc @trusted
    {
        auto r = Matches(&this, null, 0);
        r.done = true;
        r.status = failedUse(code);
        return r;
    }

    // `subject` with each lone surrogate replaced by U+FFFD, in the buffer of this MatchData; null if out of memory
    private const(wchar)[] repaired(const(wchar)[] subject) nothrow @nogc @trusted
    {
        import core.stdc.stdlib : realloc;

        if (fixCap < subject.length)
        {
            auto grown = cast(wchar*) realloc(fixBuf, subject.length * wchar.sizeof);
            if (grown is null)
                return null;
            fixBuf = grown;
            fixCap = subject.length;
        }
        ++fixGen;
        version (PCRE2D_TestHooks)
            ++repairs;
        auto o = fixBuf[0 .. subject.length];
        foreach (i, unit; subject)
        {
            const high = unit >= 0xD800 && unit <= 0xDBFF, low = unit >= 0xDC00 && unit <= 0xDFFF;
            o[i] = unit;
            if (high && !(i + 1 < subject.length && subject[i + 1] >= 0xDC00 && subject[i + 1] <= 0xDFFF))
                o[i] = 0xFFFD;
            else if (low && !(i > 0 && subject[i - 1] >= 0xD800 && subject[i - 1] <= 0xDBFF
                    && o[i - 1] == subject[i - 1]))
                o[i] = 0xFFFD;
        }
        return o;
    }

    /// Lazy range over all non-overlapping matches in `subject` (front = whole match, `Capture`).
    /// The `MatchData` holds the groups of the current match. Check `status` after iteration:
    /// `noMatch` is normal completion, anything else is an error that ended the iteration.
    ///
    /// The first search runs inside this call, so the range is already positioned on the first match.
    /// If the subject is not valid UTF-16 (and `Flags.matchInvalidUtf` / `noUtfCheck` are not set),
    /// the range is returned empty with `status == MatchStatus.badUtf` before any element was
    /// produced (`getStartchar` says where); a caller may then repair the text and call again. The
    /// subject is validated once; later steps skip the check (not with `Flags.matchInvalidUtf`, see there). A limit
    /// stop (`matchLimit`, ...) is reported the same way: an empty range or a range that ends early, with that
    /// `status`. Using another `Regex` with this `MatchData` while a range is open ends the range with `error`.
    /// `re` must stay alive while the range is used.
    Matches matches(ref const Regex re, return scope const(wchar)[] subject, size_t start = 0)
        return nothrow @nogc @trusted
    {
        return matchesWith(cast(Payload*) re.payload, subject, start);
    }

    private Matches matchesWith(Payload* p, const(wchar)[] subject, size_t start) return nothrow @nogc @trusted
    {
        const used = usePayload(p);
        if (used != 0)
            return failedRange(used);
        auto r = Matches(&this, subject, start);
        r.advance();
        return r;
    }
}

// True if `text[from .. $]` has a surrogate that is not half of a pair. A low one at `from` pairs with a high one
// just before it (the readable part may begin inside a pair). Blocks of 16 units without a surrogate are passed by a
// branch-free test, which is meant to let a compiler vectorize it; only a block with one is looked at unit by unit.
private bool hasLoneSurrogate(const(wchar)[] text, size_t from) pure nothrow @nogc @safe
{
    enum block = 16;
    size_t i = from;
    while (i < text.length)
    {
        const blockEnd = text.length - i > block ? i + block : text.length;
        bool any = false;
        foreach (unit; text[i .. blockEnd])
            any |= (unit & 0xF800) == 0xD800;
        if (!any)
        {
            i = blockEnd;
            continue;
        }
        for (; i < blockEnd; ++i) // a pair at the end of the block takes the first unit of the next one
        {
            const unit = text[i];
            if ((unit & 0xF800) != 0xD800)
                continue;
            if (unit <= 0xDBFF) // a high one needs a low one next
            {
                if (i + 1 < text.length && (text[i + 1] & 0xFC00) == 0xDC00)
                {
                    ++i;
                    continue;
                }
                return true;
            }
            if (!(i == from && i > 0 && (text[i - 1] & 0xFC00) == 0xD800)) // a low one not after a high one
                return true;
        }
    }
    return false;
}

// True if `text` has any surrogate unit (paired or lone). Without one it is valid UTF-16. The loop has no branch,
// which is meant to let a compiler vectorize it (not measured in this repository).
private bool hasSurrogate(const(wchar)[] text) pure nothrow @nogc @safe
{
    bool any = false;
    foreach (unit; text)
        any |= (unit & 0xF800) == 0xD800;
    return any;
}

/// Input range returned by `MatchData.matches`. Holds a pointer to the `MatchData`.
struct Matches
{
    private MatchData* m;
    private const(wchar)[] subject;
    private size_t pos;
    private bool emptyPrev;
    private bool started;
    private bool done;
    private bool skipCheck; // the subject is known to be valid: no check, even for the first step
    private size_t gen; // not 0: the subject is the repair buffer of the MatchData, valid while its fixGen is this
    private size_t useGen; // the MatchData's useGen when the range was made: another regex makes it stale
    /// `noMatch` after normal exhaustion; otherwise the status that stopped the iteration.
    MatchStatus status = MatchStatus.noMatch;

    private this(MatchData* m, const(wchar)[] subject, size_t pos) nothrow @nogc @safe
    {
        this.m = m; this.subject = subject; this.pos = pos;
        this.useGen = m.useGen;
    }

    @property bool empty() const scope pure nothrow @nogc @safe { return done; }
    @property Capture front() const scope pure nothrow @nogc @safe { return m.group(0); }
    void popFront() scope nothrow @nogc @safe { advance(); }

    private void advance() scope nothrow @nogc @trusted
    {
        if (done)
            return;
        if ((gen && m.fixGen != gen) // the repair buffer was rewritten by another Lossy call
            || m.useGen != useGen) // another Regex (or a bigger ovector) was put into the MatchData
        {
            done = true;
            status = MatchStatus.error;
            return;
        }
        // After the first successful call the subject is known valid: skip re-validation (avoids O(n^2)).
        const invalidOk = (m.curOptions & PCRE2_MATCH_INVALID_UTF) != 0;
        uint extra = 0;
        if (!invalidOk && (started || skipCheck || m.curNoUtfCheck))
            extra = PCRE2_NO_UTF_CHECK;
        if (emptyPrev)
            extra |= PCRE2_NOTEMPTY_ATSTART | PCRE2_ANCHORED;
        auto st = m.run(subject, pos, extra);
        if (st == MatchStatus.noMatch && emptyPrev)
        {
            // no non-empty match at this position: step one character and search normally
            if (pos >= subject.length) { done = true; status = MatchStatus.noMatch; return; }
            pos += (m.curOptions & PCRE2_UTF) && subject[pos] >= 0xD800 && subject[pos] < 0xDC00
                && pos + 1 < subject.length && subject[pos + 1] >= 0xDC00 && subject[pos + 1] < 0xE000 ? 2 : 1;
            emptyPrev = false;
            st = m.run(subject, pos, invalidOk ? 0 : PCRE2_NO_UTF_CHECK);
        }
        if (st != MatchStatus.match) { done = true; status = st; return; }
        started = true;
        const c = m.group(0);
        emptyPrev = c.begin == c.end;
        pos = c.end;
    }
}

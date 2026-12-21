# CX performance budget — evaluator steps, collection costs, the ten programs

**Status:** APPROVED (recorded 2026-10-14, cx-private#1836 step 0: "a spec
page stating ns per evaluator step and the complexity bound of every
collection operation; the ten benchmark ledgers at a small fixed size inside
`make check` with thresholds"). This page records the budget **as measured
and as gated**. A row with a gate fails `make check` when it regresses, the
same way a wrong answer does. A row without a gate is a measurement only.
Every row without a gate is listed in §5. Moving a bound is a change to its
gate case and to this page together.

## 1. How the numbers are taken

- **Build:** the shipped shape, `make build-vcx-pgo` (PGO, `-gc e`). The
  rows below were read on cx-private `release/0.18` `9b5a5a9b9` (core
  `e9b7292d`, data `c6ac165`, V fork `60a4e0d0f9`) on box-2 (Apple M3 Ultra,
  macOS arm64), 2026-10-14, at a 1-minute load of 8 to 10.
- **Clock:** the CPU clock (`[$prof:now-cpu-ns]`). Each timed run comes after
  a collection (`[$prof:gc-trigger]`) and the least of several runs is kept, so
  a descheduled run cannot decide a bound.
- **Reference:** CPython 3.12.15 (Homebrew, PGO+LTO, the PYBASE-1 baseline),
  `time.process_time_ns`, least of three runs, on the same box at the same
  minute.
- **Calibration:** a gate case never compares a time with a constant alone. It
  compares the time with a calibration measured in the same process beside it,
  which is a native `[$sum]` over the same range. A slower build (the dev
  build's ~2x) or a loaded box then moves both sides. A bound is written as
  "at most X ns, or K calibration items, whichever is more".

## 2. Evaluator steps

| Step | cx (ns) | CPython 3.12 (ns) | Gate |
|---|---|---|---|
| a compiled `[?loop]` step (`[continue [+ $i 1] [+ $s $i]]`) | 55 | 27 (`while`) | `prof-037-gap-023-loop-step-cost`: at most 120 ns, or 4 calibration items |
| a native fold item (`[$sum [$range 1 n]]`, the calibration) | 32 | 7.7 (`sum(range)`) | the calibration of prof-037 and prof-039 |
| a `[?for]` item with one `[= …]` binding and a `[yield]` | 32 | 28 (`for` + `append`) | none |
| a `[?reduce]` step through a `[?fn]` whose body is one operator | 15 | 36 (`reduce` + `lambda`) | none |
| a `[?reduce]` step through an operator placeholder (`[using [+ _ _]]`) | 110 | 36 | none |
| a `[?def]` called from a `[?reduce]` step (`[?fn ($acc $i) [$inc $acc]]`, `[?def inc ($x) [+ $x 1]]`) | 617 | 45 (`reduce` + `lambda` calling a `def`) | `prof-039-def-call-step-cost`: at most 1,200 ns, or 40 calibration items. This guards against a regression. It is not the target. |

How to read this table:

- **The walker's `[?def]` call is the outlier.** It costs 14x CPython's call.
  Every other step is within 1.1x to 4x of CPython, or ahead of it.
  `prof-039` holds today's call cost. The first evaluator lever of
  cx-private#1836 tightens that bound.
- **Where a call's 617 ns goes.** A sample of the fold above on the -O2 build:
  - 50 % is spent running the closure body through the walker (`eval_tail`).
  - 18 % is allocation. Each call builds a parameter environment in
    `build_param_call_env`.
  - 13 % is the collector's write barrier on frame slot stores
    (`vgc_wb_store`, inside `Frame.reset` and `Frame.local_set`).
  - 9 % is resolving the closure by name (`resolve_closure`, `closure_of`).
- **Compiled forms are at or near CPython.** These are the `[?loop]` step
  (cx-core-code#64) and the one-operator `[?fn]` fold, which runs as a native
  fold (cx-private#1836).

## 3. Collection operations

An array, map or set value is immutable. Every update answers a new value and
leaves the operand as it was (cxdm.md §2.5a, RULED: 1241-a). n is the item
count.

| Operation | Bound | Gate |
|---|---|---|
| array size | O(1) | none (structural) |
| array item at a position (`get`, `head`, `last`) | O(log₃₂ n) | `array-rrb-operations-agree-with-flat` (answers); none (time) |
| array append one item | amortized O(1) | `array-append-gap266-amortized-growth`; `array-append-persistent-200k` |
| array put one position | O(log₃₂ n) | `array-put-persistent-20k`; `array-put-persistent-200k`; `array-put-persistent-shares-and-keeps` |
| array join, `subarray`, `tail`, `pop` | O(log₃₂ n) | `array-join-persistent-20k`, `-200k`; `array-tail-persistent-20k`, `-200k`; `array-pop-append-persistent-20k`, `-200k` |
| array walk of every item (iteration, equality, hashing, canonical form, a codec) | O(n) | none (structural) |
| map put of a new key | amortized O(1) | `map-put-gap267-amortized-growth` (16,000 puts at most 16x 2,000) |
| map get | O(1) expected on a wide map (the lookup index, cxdm.md §2.6), O(n) on a map under the index threshold | none |
| set add, singleton union onto a grown set | amortized O(1) | `set-gap-312-set-add-amortized`; `set-gap-312b-set-add-amortized-through-a-step` |
| set contains | O(1) expected | `set-contains-gap269-builtin-call-cost` (at most 1.5x an `=` filter) |
| bigint add | O(words) | `math-bigint-add-gap271-cost-per-word` |
| decimal division by a long divisor | bounded (20 divisions by a 1,010-place decimal under 50 ms) | `math-div-decimal-gap275-long-divisor-cost` |
| a fold that grows or updates a collection one step at a time | O(n log₃₂ n) in all, never O(n²) | the persistent cases above |

## 4. The ten programs

The cx ports of the Computer Language Benchmarks Game (cx-examples
`benchmarks/*`) are vendored in `bench/game/`. They run at a fixed small size
inside `make check` (`make bench-game`, `scripts/bench_game.sh`). Each program
fails the build on a wrong answer, checked against the recorded sha256, or on
a run over 3x its recorded user CPU. The record is `bench/game/game.cxd`. It is
re-recorded with `RECORD=1 scripts/bench_game.sh` only after a deliberate
change. The official-size table against Python is kept on cx-private#1836 and
#1886. It is not part of this page.

fannkuch-redux differs from the cx-examples port in how it splits the work
(cx-core-code#145, the mp cell): it gives `[par]` the n·(n-1) subtrees two
levels down, each with n-2 left to permute, where the port gives it the n
subtrees of the whole array. Twelve equal tasks at n = 12 bound the speedup at
twelve, and on a machine of fast and slow cores the tasks the slow cores took
bound the wall (8.3x from width 1 to 28 on 8 + 4 cores against 8.7x for the
reference under `multiprocessing.Pool`, which splits the permutations in 150
chunks); with 132 tasks a worker that finishes takes the next. The answer is
the same for every n. Test `cli_umbrella_test.v`
`test_bench_game_fannkuch_redux_gives_par_a_task_per_subtree_two_levels_down`
(red before: 7 tasks at n = 7, and n = 2 answered `0` and `()`).

## 5. Rows without a gate (the next levers)

1. **The `[?def]` call (617 ns, 14x CPython):** the evaluator half of
   cx-private#1836. The owner ruled it (EVAL-1 … EVAL-4): the walker's call
   path is not tuned; the answer is the native tier of section 6.
2. **The operator placeholder fold step (110 ns, 3x):** a `[using [+ _ _]]`
   still runs through the walker, where the `[?fn]` form is native.
3. **The collector's fixed cost per cycle:** 103 µs per collection at a
   1 MB live set (pi-digits 3000), against the v#15 bar of under 100 µs; 0.4
   to 0.8 ms at a 3 to 5 MB live set. An allocation-heavy stream, for example
   `csv:rows` grouped by a key, pays it about 800 times for 2,000,000 rows.
   Section 7 has the collector's rows.
4. **Record construction:** cx-private#1925 (shape-shared records) and #1869
   (the workload rows).

## 6. The native tier (cx-private#1934; EVAL-2, EVAL-3, EVAL-4)

The owner ruled the evaluator's path on 2026-10-14: a resolution IR, then the
IR translated to V and compiled to native code, ahead of time first (`cx
build`), then at run time. The tree walker is the fallback for forms the
compiler does not cover, and it is not tuned. Each slice lands with its
measured row (time and peak RSS against Python 3.12.15, interleaved, three
runs), and the conformance corpus stays green under the native tier.

| Tier | Target | Measured on | Gate |
|---|---|---|---|
| the resolution IR (slice 1) | no Benchmarks Game program slower than the landed PGO head; the corpus green with the compiled path on and off | the ten programs at the official size | none yet (the row is posted on #1934) |
| `cx build`, ahead of time (slice 2) | compiled-language parity on the Benchmarks Game rows the native subset covers, time and peak RSS | the deployment binary built with the optimizing C compiler and PGO; the Go column once the GOLEDG-1 ledger (cx-private#1935) exists | set when the slice lands |
| unboxed numerics (slice 3) | arithmetic on values the IR proves are numbers runs in registers with no tag check | the numeric Benchmarks Game rows (n-body, spectral-norm, mandelbrot) | set when the slice lands |
| the run-time tier (slice 4) | a hot pure function compiled through V with tcc in tens of ms, then 10x or more faster than the walker; start-up unchanged | a running script's hot function, compile time and the call's cost | set when the slice lands |

**Counts across workers (cx-core-code#145).** A def's compiled runs and bails,
its native bails and answers, and its native state are shared by every `[par]`
worker that calls it, and each count is an atomic add: no worker's count is
lost. The def leaves the native path (for the compiled tree) on the bail whose
own count passes 16 and four times the def's compiled runs, and a worker that
reads the native function ready also reads the function and signature stored
before it. A def's answered runs count to 65,536 and then stand, so the
process witnesses (`compiled_def_runs`, `native_runs`) count each def's first
65,536 answers exactly (test `vcx/code/native_counts_test.v`).

**Arguments over the item cap (cx-private#1934, lever 7).** A native call
copies its arguments in, so a call whose arguments carry more than 4,096
collection items runs on the compiled tree — a fold's step over a growing
accumulator would otherwise copy it whole at every step, quadratic where the
compiled tree's persistent vector step is O(log32 n). A def converts an
argument over that cap in at most sixteen times; after the sixteenth the cap
holds as before. A call made once or a few times with a large value
(binary-trees' `[$check $long-lived]` over the 2^17-node tree) converts it
linearly and walks it natively, where it walked the tree's walker nodes; a fold
over a growing accumulator loses at most sixteen copies, bounded and linear. A
persistent vector argument stays on the compiled tree whatever the count, and
the arena's own cap holds. The sixteenth over-cap conversion is the count the
def's workers share (an atomic add, as its bails). A def's own unit in a built
executable reads the image's seed for its own name and arity as the type its
self calls take (the training run records a def's noted answer as that seed
when it signs the def), where a def first called from a compiled tree's run of
a body refused natively had no noted answer at its own generation and was
refused for good (test `vcx/tests/native_arg_over_cap_test.v`;
`cli_umbrella_test.v` `test_cx_build_native_seeds_a_definitions_own_answer`).

**First run of a binary.** The run-time tier builds and loads a hot def's
library on a background thread; until it is ready the def's calls run on the
compiled tree. On the first run of a freshly written `cx` binary the build
thread's first pass through the binary's code is slower (its pages are read and
checked for the first time), so more of the run is on the compiled tree, whose
garbage raises the collector's goal: fannkuch-redux at 11 read 36.6 MB
peak on that run and 19–20 MB on the runs after it (cx-core-code#145).
`CX_NATIVE=sync` builds and loads on the call that makes the def hot, and reads
the same peak on every run.

**A unit the image holds (cx-private#1934, lever 8a).** In a built executable
the call that generates a def's unit links it from the image under the
backend's lock, and the slot is ready when the lock is released: a call that
reached the slot meanwhile — a `[par]` worker on the same def — runs the unit.
Before, the slot read building until the generating call had linked it, and
every call that met it building ran the whole call on the compiled tree:
binary-trees' seven depth lines under `[par]` (four workers) ran three of them
— depths 6, 8 and 10, the workers dispatched while the first generated the
unit — on the compiled tree, 16,384 + 4,096 + 1,024 nested native calls of
`check` over walker-built trees. A unit the image does not hold is compiled at
run time as before, and a call that meets that compile runs on the compiled
tree (test `cli_umbrella_test.v`
`test_cx_build_native_par_workers_run_the_unit_linked_meanwhile`).

**A body run once (cx-private#1934, lever 10).** The training run signs a
walker-hosted body (a comprehension, fold or loop the walker meets, outside
any def) at its first run's answer, as it signs a def at its first call's
answer; a built executable signs a body at its first run, so the unit it
generates is one the image holds. Before, the training run generated a hosted
body only at its second run, and a body a program runs once — n-body's
`[?const pairs …]`, evaluated at the module's load — was not in the image:
the executable compiled it at run time, running the C compiler at every start
on a machine without that unit in its cache (n-body 500,000: 0.70 s and
51.7 MB on that start, 0.04 s and 10.3 MB after it). A unit the image holds
reads no compiler and no cache (test `cli_umbrella_test.v`
`test_cx_build_native_holds_a_hosted_body_run_once`).

**A built program's own modules load as the stdlib does (cx-private#1934,
lever 12).** A `cx build` executable carries the writer's module files in its
payload (cx-private#1951), read and parsed by the build into the closure it
carries. So the executable loads a payload module as it loads a bundled text
(cx-private#1977): heads only, each pure def built lazily (cx-core-code#145)
and its body parsed at its place in the file at the def's first call, so a
refusal raised in it names the file's line and column as before. A `--native`
build's training run runs the program with the same carried modules, not the
files on disk — as OUT will, and under the grants `cx build` needs for them:
none (test `cli_umbrella_test.v`
`test_cx_build_native_carries_the_programs_own_modules_with_no_read_grant`;
before, the training run was a plain run of the program file and refused its
own path-form `[?lib]` the read). Before, a
payload module loaded as a writer's file loads under `cx run`: every DefNode
parsed and kept, every def built at import — n-body's own module, 4.7 KB of
source, cost 1.9 MB of a 10.3 MB start, and a module of sixty twelve-term
defs 2.2 MB. The same file read from disk by `cx run` still loads in full,
checked at load (test `build_payload_module_test.v`). A def the executable
forces pays for its own body only: its head keeps the span's byte offset the
loader's scan read, and the body's position is counted from there in place
— no scan of the file for every def's position, no copy of its prefix — so a
program that calls every def of its module (n-body does) costs no more than
the eager build did (test `cli_umbrella_test.v`, the payload module whose 300
defs are all called: lazy at or under eager on the same executable).

**A native answer held by a binding (cx-private#1934, lever 8b).** A def call
a `[?let]` binds, answering a tree natively from scalar arguments alone, keeps
its answer where it was built: the call's arena, behind a held node
([`cxdm.md` §2.10](cxdm.md) "Held value", a Node of kind `NativeHeld`). The
binding's slot holds the node; a native callee whose signature names the tree
type takes it by its handle — no copy, no item cap — and a general reader of
the slot (a walker form, a capture, the compiled tree of a callee that did
not run natively) forces it once into the walker's nested arrays, the memo
answering every later read. The arena goes back at the binding's exit, on
every exit path; the memo outlives it. Before, binary-trees' `[= $long-lived
[$tree $deepest]]` was converted out into 2^17 walker nodes at once although
its only reader, `[$check $long-lived]`, is native: the walker copy doubled
the peak and slowed every depth line the collector scanned it under. An
answer whose memory could reach outside the call's own arena — a call over a
collection or an opaque argument, a def with free names — is converted out as
before (tests `native_held_binding_test.v`; `cli_umbrella_test.v`
`test_cx_build_native_holds_the_long_lived_tree`).

**A native answer read back (cx-examples#249).** A native answer converted out
into the walker's values builds each array as the compiled tree's `[]` and
`[a, b]` build it: every empty array is the one shared empty array value (an
array is immutable to the program, and the compiled tree's `[]` literal is
already one value), and no array names an attribute block of its own. Before,
every leaf of a binary-trees answer read back was a fresh element with fresh
empty attribute and item blocks: `cx run.cx 21`'s stretch tree held 730 MB
with the native tier on against 413 MB with it off (test
`native_tree_answer_test.v`).

**An answer nothing reads (cx-platform-store#99).** A hosted call whose answer
is bound to a `[?let]` name that no later binding and not the body reads, and
whose declared answer is a collection, hands native code the empty collection:
no item of the answer is converted. An err it answers is still the run's
answer. The bulk-load row's native program called `put-docs` 100 times at
1,000,000 rows and converted its 10,000 hashes into the run's arena on each
call, read by nothing: 4.9 ms of the timed calls on the measuring box.
`CX_NATIVE_UNREAD=0` turns the rule off (test `native_unread_answer_test.v`).

**A collection handed to a hosted call (cx-platform-store#99).** A
`[?let]`-bound collection that a later hosted call of the same unit takes as
an argument — the name itself, or a field of a record literal — is converted
to the walker's value once, where the name is bound, and the call takes that
value; a collection only native code reads is never converted. The value goes
with the loop round's arena release, as every given value does. The walker
builds such a collection once where the program binds it; native code built it
in its own form and converted it on every call that took it. On the bulk-load
row that was 15 to 19 ms of the 100 timed `put-docs` calls at 1,000,000 rows
(the documents and their 10,000 aliases a call), and native / walker read
1.03 to 1.04 with the rule off against 0.986 with it on. `CX_NATIVE_PREGIVE=0`
turns the rule off (test `native_pregive_test.v`). `CX_NHOST_PROF=1` prints,
per hosted call site at exit, the time spent converting its arguments and its
answer.

**A call's pages go back, and one leaf (cx-private#1934, lever 9).** A native
call's arena takes its standard chunks (64 KB) from the system and gives them
back to it when the call's answer has been read — the thread's two kept
chunks aside — never through `malloc` and `free`: a freed malloc block of
that size stays resident in its zone, so a dropped phase's memory stayed
under the next phase's peak. binary-trees 16 as OUT built and dropped the
stretch tree (6 MB) before the depth lines ran, and the lines' 5 MB peak
stacked on it: 22 MB against Go's 18.1. A chunk over the standard size is
mapped the same way, its mapped size in a 16-byte header at its start, and
unmapped at its free — a freed 1 MB malloc block stays resident on macOS too
(the large cache). And the empty
tree `[]` — a leaf, 2^d of them in a tree of depth d — is one static leaf per
unit, not a 16-byte arena header each: the depth-17 stretch tree is 4 MB, the
held depth-16 tree 2 MB. Nothing the generated C emits writes into a literal
(every item store is into an array the same form made; a put in place is into
the call's own built array). The executable's peak reads under 18 MB (tests
`vcx/code/native_arena_pages_test.v`; `native_held_binding_test.v`, the held
arena's size; `cli_umbrella_test.v`
`test_cx_build_native_holds_the_long_lived_tree`, the 18 MB bar).

**A def call's answer given straight to a def call (cx-examples#249, change
14).** A def call among whose arguments (at most four, unlabelled) a def call
stands — binary-trees' `[$check [$tree $stretch]]` — runs that inner call with
its answer held as a binding's is: a native callee takes it by its handle, any
other reader forces it once, and the arenas go back when the outer call
answers. The walker does the same for `[$f [$g ARGS]]` over plain values when
both names are compiled pure defs. Before, the stretch tree was read back into
nested arrays and then copied into the check's arena (tests
`native_held_binding_test.v`
`test_a_def_calls_tree_answer_given_to_a_native_def_is_held_and_taken_by_handle`,
`test_a_held_argument_given_to_a_walker_def_is_forced_once`).

**A learned shape kept between runs (cx-examples#249, change 15).** The answer
shape a def's run-time unit is signed with is written beside its library in
the on-disk native cache, keyed by the def's text (its name, parameter names
and body) and by the build that learned it (the core commit and the C flags).
A later process reads it at the def's first call and turns the def native
there — signing it on that first call's argument types, as a built
executable's image seeds do, not after the hot-run count — and loads a library
the cache holds on the calling thread, so the def's first and often largest
call runs natively: binary-trees' stretch tree, tree's first call, was the run
that learned the shape, built as nested arrays. The shape is a hint: a shape
whose generation refuses, or under which a native run bails, is forgotten in
the process and removed from the cache, and the def learns its shape from its
own runs as before; every answer is the walker's either way. A program whose
first call passes arguments of an atypical shape is signed on them (tests
`native_held_binding_test.v`
`test_a_second_process_runs_a_learned_def_natively_at_its_first_call`,
`test_a_wrong_cached_shape_is_forgotten_and_the_right_one_relearned`).

**A held call signs its def (cx-examples#249, change 16).** In a process
with no shape in the cache (a program's first run), a def turns native after
its hot-run count, on the shape its first answer had, and its calls run on the
compiled tree until then. A call whose answer the caller holds (a `[?let]`
binding's, a def call's argument), and a call that takes a held tree, signs
the def at that call instead: generated under the def's noted answer, else
under none (a def with no self call), else under each shape such a call's
answer takes — the tree, an int, a float, a bool — the first that generates;
its library is built on the calling thread and runs that call. A call whose
answer is held signs only on a tree answer over scalar arguments, the answer it
can hold. Before, binary-trees' stretch tree — tree's first and largest call,
given straight to check — was the run that learned tree's shape on the
compiled tree, built as nested arrays and copied into check's arena: `cx
run.cx 21` peaked at 939–1,020 MB on its first run against 256 MB on the runs
after it. The shape is a hint as a learned one is: generation refuses a self
call whose answer is not it, a native run that bails under it forgets it, it is
tried once a process, and it is kept in the cache when the library is built;
a shape tried at such a call that does not generate is no refusal — none is
traced, the next shape is tried, and a def no shape generates learns its shape
from its own runs as before, its refusals traced then
(tests `native_held_binding_test.v`
`test_a_first_process_signs_a_held_call_and_holds_its_tree_answer`,
`test_a_held_call_of_a_def_answering_no_tree_is_not_signed_there`).

**A pack over native ints (cx-examples#249, mandelbrot).** `[$bytes:pack F V]`
inside a native function, V a sequence of ints the function built, packs
straight from that sequence when F's fields are integer fields and pad bytes
only (bytes.md §3.7): no int value is made per item. Before, the call went to
the evaluator with V read back item by item — mandelbrot 16,000 made 2,000
int values a row, each garbage after its row's pack. And a pack reads its
format as runs on every path: a counted field (`2000B`) is one run, not 2,000
parsed fields written out (about 64 KB of garbage a row). The pack's rules are the
evaluator's: a value outside its field, a count that does not match, or any
other field (`f`, `d`, `?`, `s`) takes the evaluator's path, whose answer or
err is the walker's (test `native_host_shapes_test.v`
`test_bytes_pack_over_native_ints_packs_natively`).

**A bytes value joined and written from its image (cx-examples#249,
mandelbrot).** A bytes value's one in-memory form is its image (`0x` and two
hex digits a byte). `[$bytes:concat PARTS]` over bytes values writes the
answer's image straight from the parts' images, `[$bytes:length B]` reads the
length off the image, and `[$io:write-file-bytes]` / `[$io:append-file-bytes]`
decode the image 64 KB at a time as they write; none decodes a whole value.
Before, the concat decoded every part, copied the octets into one buffer and
imaged it, and a write decoded the whole image first: 48 parts of 1 MB peaked
at 349 MB, 205 MB after; mandelbrot 16,000 does both for each block of 1,024
rows. A string part, or a payload that is not an image, takes the octet path
as before (test `bytes_concat_memory_test.v`).

**A `[par]` worker waits for a function being built (cx-core-code#145).** A
def past its hot count has its native function built on a thread of its own
while the compiled tree serves its calls meanwhile. On a `[par]` worker that
service was the cold run's peak: fannkuch-redux 11's four workers ran the
compiled tree — a rotated array per permutation — for the build's second,
the collector's per-thread headroom rose and stayed, and the program
peaked at 38 MB resident against 15 MB warm (its own process, sampled; the
OS's maximum resident set size for the run read 59–71 MB, the C compiler the
run spawns counted in). So a `[par]` worker whose def
is building (the state it reads, or the build it just started) waits for it,
up to 30 s, and runs the call natively once it is ready; past the bound, on
the main thread and outside `[par]`, the compiled tree serves the call as
before. The wait costs the build's time once, which the cold run paid on the
compiled tree anyway (3.78 s against 2.94 s warm, before and after). Test
`cli_umbrella_test.v` `test_cx_par_workers_cold_run_peaks_as_its_warm_run_does`
(red before: 38 MB cold against 15 warm, the program's own peak; the bar is
cold at or under warm plus a half).

**A background build collects once (cx-core-code#145).** What a cold run
allocates before its functions are ready — the compiled tree's runs up to the
hot count, the generated source and its builders, the C compiler's command and
output — is small objects under the collector's goal: no cycle ran between a
cold run's start and its end, and each of its builds stood on the one before
(fannkuch-redux 11 under `[par]`: five units built in the first 1.3 s, 2.6 MB
of free spans at the end against 0.6 warm, 14.1 MB resident against 11.2). So
the thread that builds a function collects once when the function is
published, which also returns the free spans to the system — while the
collector's memory in use is at or under 16 MB; a program past that does not
stop for the megabyte a build leaves. The cold run reads 12.6 MB; a warm run
builds nothing and collects for no build. Same test (red before: no
collection named in the cold run's trace).


## 7. The collector (cx-private#1836, the collector half)

The collector is the V fork's `-gc e` (vgc): a concurrent, conservative,
non-moving mark-sweep with a dirty-span write barrier. Its rows below were read
on the fork at H12 (`4aeb065de6`), scratch -O2 builds of one tree, three runs
interleaved, `VGC_GCTRACE=2`, on box-2 at a 1-minute load of about 11.

| Row | cx | Bound | Gate |
|---|---|---|---|
| a collection at a 1 MB live set (pi-digits 3000, 145 cycles) | 103 µs per cycle: data-segment scan 48, stacks 17, sweep 16, mark 14, clear 4, count 3, stop 1 | under 100 µs (cx-home/v#15, BAR15 = (a)) | none (v#15 is open) |
| the same at k = 1 on template-render 5000 | 216 µs per cycle | none | none |
| the pause share of pi-digits 3000 | ~15 ms of 0.23 s user (~6.5 %) | none | none |
| peak RSS over the live set (pi-digits 3000) | 16.9 MB; Python 3.12.15 14.5 MB | the empty program's RSS (9.3 MB) + the live set (~1 MB) + the planned headroom (2 MB) = about 12.3 MB (v#15) | none (v#15, #1886) |
| peak RSS, fasta 2,500,000 | 17.0 MB; Python 13.9 MB | Python's (PARITY-1, #1886) | none (#1886 is open) |
| the write barrier on template-render 20000 | +1.05 % user time against a build with the barrier compiled out | under 1 % (cx-private#1924) | none (#1924 is open) |
| the workload peak rows (code streaming, convert, fmt 8k, csv bulk, flow saga, json codec, pi-digits) | `bench/baseline.json` | 10 % over the recorded baseline; rows marked `load_sensitive` are judged only on a quiet box | the loop's `perf-pair` step |

**How the goal is set.** After each cycle, the next collection's goal is the
marked bytes plus the larger of two amounts: the marked bytes (GOGC = 100, as
in Go) or the adaptive headroom. The adaptive headroom answers the collector's
own CPU cost over the mutators' wall time between cycles (cx-home/v#42):
- over ~2 %, the headroom doubles;
- under ~0.25 %, it halves.

It is capped at 64 MB, scaled by the allocating threads up to 4x. A single
allocating thread's floor is the marked set itself (cx-home/v#14), so a 1 MB
live set runs a 3 MB goal. Peak RSS is therefore about twice the largest live
set a cycle observes. A program whose live set peaks briefly reads a peak that
depends on where its cycles fall.

**Conservative stacks.** Every word of every registered thread's stack is a
possible root, and so is every word of the writable data segment. The
read-only `__DATA_CONST` is left out (v#15 lever 4). A callee's frame can
cover slots that an earlier callee wrote, and it can leave them unwritten
until its own calls run. A dead tree whose root is still in such a slot stays
marked. A multi-pass pipeline that builds a large tree in one step and calls
the next step from the same frame clears the dead stack at the step boundary.
The fmt lane does this with `fmt_stack_scrub` (cx-core-data). Without it,
`cx fmt` of the 8k-record bench document peaked at 402.6 MB instead of
265.7 MB. That was the loop's perf-pair red on cx-private `020a4a1e0`: the
fork's #1924 cut 3e changed only the frame layout, and the layout decided
which slot survived.

The evaluator clears its own dead stack the same way, at a fold's next step,
a comprehension's next item and a def's call (`cx_stack_scrub`, up to 256 KB
below the frame). It zeroes only the pages the thread has touched. A stack
page a thread never reached is zero already and holds no slot, and writing
zeros to it makes it resident: a thread that evaluates 20 KB deep paid 256 KB
of resident stack for its first scrub, and fannkuch-redux's evaluating thread
and four `[par]` workers paid 1.2 MB of an 11 MB process (cx-core-code#145).
`mincore` names the touched pages on macOS and Linux. A scrub point and a
fold's step keep the answer for sixteen scrubs, since a `mincore` costs four
times the 256 KB memset; a literal's element asks every time. Elsewhere the
scrub zeroes the whole 256 KB.


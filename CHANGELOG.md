# Changelog

All notable changes to CX are recorded here. Per-release deep-dives
live in the top-level `RELEASE_NOTES_v*.md` files; migration
instructions live alongside each release-notes file (e.g.
[`RELEASE_NOTES_v0.8.0.md`](RELEASE_NOTES_v0.8.0.md)).

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/);
versioning follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html)
plus the additional [`spec/governance.md §9` versioning rules](spec/03-approved/process/governance.md#9-versioning)
for the multi-axis CX project (language version, ABI version, format
version, library version).

## [Unreleased]

### Every change since 2026-09-24, by area

One line for each issue completed from 2026-09-24 to 2026-12-20 in the v0.18
milestone, across the cx-home repositories, or named by a commit on
`release/0.18`: 1,109 issues. Issues closed as not planned or duplicate are
left out. "No change:" marks an issue that closed with no code change of its
own.

#### Language and evaluator

- Fixed: a top-level `[?receive]`, `[?send]` or `[?select]` now blocks while a worker can still make progress, instead of answering CXER0202 at once. ([cx-core-code#115](https://github.com/cx-home/cx-core-code/issues/115))
- Fixed: a chain of 1,000 workers over rendezvous channels no longer crashes or hangs, and its memory use is now close to Python's. ([cx-core-code#116](https://github.com/cx-home/cx-core-code/issues/116))
- Fixed: a `[?select]` send case on a rendezvous channel is now ready whenever a receiver is waiting. ([cx-core-code#117](https://github.com/cx-home/cx-core-code/issues/117))
- Fixed: `[?select]` now evaluates the expression of every send case once at entry, not only the chosen one. ([cx-core-code#118](https://github.com/cx-home/cx-core-code/issues/118))
- Fixed: a `[?select]` receive case on a closed, drained channel now runs its handler with CHANNEL_CLOSED instead of failing with CXER0202. ([cx-core-code#119](https://github.com/cx-home/cx-core-code/issues/119))
- Fixed: the `[?select]` case spelling in the spec is now the one that works, `[case [from CH $msg] HANDLER]`; a handler inside the clause is refused with CXER0001. ([cx-core-code#120](https://github.com/cx-home/cx-core-code/issues/120))
- Fixed: two `[?channel]` declarations with the same name are now separate channels instead of silently sharing one queue. ([cx-core-code#121](https://github.com/cx-home/cx-core-code/issues/121))
- Fixed: 64 or more live worker threads no longer corrupt memory; the per-thread tables now hold at least 1,024 live threads. ([cx-core-code#122](https://github.com/cx-home/cx-core-code/issues/122))
- Fixed: float64 reading is now correctly rounded (nearest, ties to even), so `1e23`, subnormals and deep underflow read as other languages read them. ([cx-core-code#127](https://github.com/cx-home/cx-core-code/issues/127))
- Fixed: a fault in an observe closure given to `[?with-error-hook]` is no longer dropped silently; it now shows on stderr, and a def declaring `$e::err` receives the err. ([cx-core-code#152](https://github.com/cx-home/cx-core-code/issues/152))
- Fixed: a `::err` typed parameter now receives an err argument and the call is made, instead of the err propagating past it. ([cx-core-code#153](https://github.com/cx-home/cx-core-code/issues/153))
- Fixed: an err in a `[?str]` interpolation hole now propagates as itself, with its own code and message, instead of CXER0100 non-scalar. ([cx-core-code#155](https://github.com/cx-home/cx-core-code/issues/155))
- Fixed: a second walk of a single-use iterator such as `csv:rows` or `io:line-iter` now fails with CXER0105 instead of replaying the first items. ([cx-core-code#170](https://github.com/cx-home/cx-core-code/issues/170))
- Fixed: a `[?match]` whose scrutinee calls a closure no longer runs the call twice when an arm is an `[err ...]` pattern. ([cx-core-code#171](https://github.com/cx-home/cx-core-code/issues/171))
- Fixed: a direct `time-` builtin call with too few arguments now answers CXER0100 naming the builtin instead of crashing the process. ([cx-core-code#180](https://github.com/cx-home/cx-core-code/issues/180))
- Fixed: `[$nth seq 1.0]` now blames the non-integer index instead of claiming the sequence argument is wrong. ([cx-core-code#187](https://github.com/cx-home/cx-core-code/issues/187))
- Fixed: `[$string]` of a multi-item sequence now refuses with CXER0100 instead of silently answering only its first item. ([cx-core-code#193](https://github.com/cx-home/cx-core-code/issues/193))
- Fixed: a bigint result that fits in int64 stays an int, and `[cast ... :bigint]` keeps a later product as a bigint so it no longer overflows. ([cx-core-code#194](https://github.com/cx-home/cx-core-code/issues/194))
- `[$sort xs {compare: FN}]` now sorts with a two-argument comparison function; the sort is stable and `order: :desc` reverses it. ([cx-core-code#196](https://github.com/cx-home/cx-core-code/issues/196))
- A computed call head now works: `[[EXPR] ARG ...]` applies the value of the head expression to the arguments. ([cx-core-code#199](https://github.com/cx-home/cx-core-code/issues/199))
- `[?await-all]`, `-any` and `-race` now accept a `[?for]` generator of futures directly. ([cx-core-code#200](https://github.com/cx-home/cx-core-code/issues/200))
- A `[?str]` hole holding a sequence, map or element now renders its compact canonical form instead of being refused. ([cx-core-code#202](https://github.com/cx-home/cx-core-code/issues/202))
- An under-applied partial such as `[* _ _]` under `[?map]` now says how many holes it has and points to the `[?fn]` form. ([cx-core-code#203](https://github.com/cx-home/cx-core-code/issues/203))
- `$concat` now joins arrays into an array and sequences into a sequence. ([cx-core-code#205](https://github.com/cx-home/cx-core-code/issues/205))
- Fixed: an impure def iterating `$xap:state` maps directly in a `[?for]` now sees maps, as it does through a helper def (a memory-safety fix in the V runtime). ([cx-core-code#208](https://github.com/cx-home/cx-core-code/issues/208))
- Fixed: the aggregate kernels' `stddev` now matches `$math:stddev` to the last digit; a fused multiply-add had rounded it differently. ([cx-core-code#210](https://github.com/cx-home/cx-core-code/issues/210))
- Fixed: `$_position` and `$_last` inside a CXPath predicate in a `[?def]` body no longer refuse with CXER0231. ([cx-core-code#212](https://github.com/cx-home/cx-core-code/issues/212))
- Fixed: `[delete-attr [?name EXPR]]` now parses, so a computed attribute name works in `delete-attr` like every other modify operator. ([cx-core-code#213](https://github.com/cx-home/cx-core-code/issues/213))
- Fixed: `[set-attr NAME ()]` now refuses an empty value instead of writing the text `()`. ([cx-core-code#214](https://github.com/cx-home/cx-core-code/issues/214))
- Fixed: an if-guard read of a map or array that misses no longer allocates and frees an error value on every miss. ([cx-core-code#225](https://github.com/cx-home/cx-core-code/issues/225))
- Fixed: `[?await-all]` over a `[?for]` generator of futures could return an address as its first answer. ([cx-core-code#229](https://github.com/cx-home/cx-core-code/issues/229))
- Fixed: a compiled run's frame-backed argument arrays no longer let a builtin's slice write a header byte into the C stack. ([cx-core-code#234](https://github.com/cx-home/cx-core-code/issues/234))
- Fixed: a `[?const]` inside a body is now refused, since constants are allowed at top level only and bind once. ([cx-core-code#235](https://github.com/cx-home/cx-core-code/issues/235))
- Fixed: `validate-shape` now reads map keys, so fields of a map record are no longer all reported as missing. ([cx-core-code#237](https://github.com/cx-home/cx-core-code/issues/237))
- Geo functions can now be called inside quoted store queries. ([cx-core-code#238](https://github.com/cx-home/cx-core-code/issues/238))
- Fixed: Geo functions now accept the attribute form shown in `geo.md` for a point and a bounding box instead of failing with a wrong no-callable error. ([cx-core-code#239](https://github.com/cx-home/cx-core-code/issues/239))
- Fixed: a geo bounding box built from two points now treats them as opposite corners, so points given north-east first no longer produce a box with min-lat above max-lat. ([cx-core-code#240](https://github.com/cx-home/cx-core-code/issues/240))
- Fixed: a grouping that binds a bare literal now uses the literal instead of summing the first column on the fused path. ([cx-core-code#245](https://github.com/cx-home/cx-core-code/issues/245))
- `cx pivots` gains a `[having …]` clause that filters groups on their aggregates in the same pass. ([cx-core-code#248](https://github.com/cx-home/cx-core-code/issues/248))
- `cx pivots` gains `[$avg …]` as a built-in aggregate with a decimal-precision option. ([cx-core-code#249](https://github.com/cx-home/cx-core-code/issues/249))
- `cx pivots` gains a column axis: `[pivot-by $r.year]` turns a key's values into columns, giving a cross-tab. ([cx-core-code#250](https://github.com/cx-home/cx-core-code/issues/250))
- `cx pivots` gains a `[join …]` clause inside `?for`, run as a hash join on the fused path. ([cx-core-code#251](https://github.com/cx-home/cx-core-code/issues/251))
- `cx pivots` gains top-n per group (`[limit n]` inside a group) and ordered window measures such as running sum and rank. ([cx-core-code#252](https://github.com/cx-home/cx-core-code/issues/252))
- `cx pivots` can load typed CSV: `[$csv:rows … {types: …}]` casts columns as it reads. ([cx-core-code#253](https://github.com/cx-home/cx-core-code/issues/253))
- `cx pivots` gains multi-key ordering with directions, for example `[order-by ($r.total desc, $r.name)]`. ([cx-core-code#254](https://github.com/cx-home/cx-core-code/issues/254))
- `cx pivots` gains `[$describe …]`, giving count, mean, min, max and stddev of a column or group column in one record. ([cx-core-code#255](https://github.com/cx-home/cx-core-code/issues/255))
- `cx pivots` can write a result out: rows to CSV or Parquet in one call, and a plain-text table for the terminal. ([cx-core-code#256](https://github.com/cx-home/cx-core-code/issues/256))
- `cx pivots` gains `[$median …]`, `[$stddev …]` and `[$percentile p …]` as built-in aggregates on the fused path. ([cx-core-code#259](https://github.com/cx-home/cx-core-code/issues/259))
- `cx pivots` gains `[$first …]`, `[$last …]` and `[$nth n …]` per group, in group order or a given order. ([cx-core-code#260](https://github.com/cx-home/cx-core-code/issues/260))
- `cx pivots` gains computed group keys such as `[group-by [$year $r.date]]` and date parts as keys. ([cx-core-code#261](https://github.com/cx-home/cx-core-code/issues/261))
- `cx pivots` gains projection in `?for` with `[select a b]` and `[rename old new]` on the yielded record. ([cx-core-code#262](https://github.com/cx-home/cx-core-code/issues/262))
- `cx pivots` gains null handling: `[$fill …]`, `[$coalesce …]`, `[$count-nonnull …]` and a stated null rule for each aggregate. ([cx-core-code#263](https://github.com/cx-home/cx-core-code/issues/263))
- `cx pivots` gains `[$union A B]` and `[$union-all A B]` to combine row sets with the same columns as a `?for` source. ([cx-core-code#264](https://github.com/cx-home/cx-core-code/issues/264))
- Fixed: cancelling a finished future no longer leaves its thread revoked, so later bodies on that thread keep their capabilities. ([cx-core-code#265](https://github.com/cx-home/cx-core-code/issues/265))
- The `cx pivots` fused pass now gives byte-identical answers at 1, 4, 8 and 28 cores. ([cx-core-code#271](https://github.com/cx-home/cx-core-code/issues/271))
- Fixed: a command called in tail position no longer runs past its `[effects]` narrowing. ([cx-core-code#277](https://github.com/cx-home/cx-core-code/issues/277))
- Fixed: the plan record of a fused selection now reports its bindings, order-by and limit clauses correctly. ([cx-core-code#280](https://github.com/cx-home/cx-core-code/issues/280))
- Fixed: on x86-64 macOS the interpreter could look up a different variable name than the script wrote, because memory was reused while in use. ([cx-core-code#282](https://github.com/cx-home/cx-core-code/issues/282))
- Fixed: a grouping's plan record now reports its clauses correctly after a lookup binding is inlined. ([cx-core-code#283](https://github.com/cx-home/cx-core-code/issues/283))
- Fixed: `CX_STRICT_FALLBACK` no longer refuses a comprehension that performs an effect per row, which no kernel can take. ([cx-core-code#285](https://github.com/cx-home/cx-core-code/issues/285))
- Fixed: a typed table cell that does not parse as its type, such as `abc` as `::int` or `+` as `::bool`, now refuses with `CXER0290` instead of reading as a default. ([cx-core-data#90](https://github.com/cx-home/cx-core-data/issues/90))
- Evaluator errors now carry a source position, `at='L:C'`, so a runtime refusal can say where in the program it happened. ([cx-private#1545](https://github.com/cx-home/cx-private/issues/1545))
- Fixed: `[?cx include]` now requires the `read` grant and path admission before reading a file, as the security spec says it must. ([cx-private#1556](https://github.com/cx-home/cx-private/issues/1556))
- Fixed: clause refusals in `[?if]` and `[?let]` now raise their own directive-specific error codes instead of the generic CXER0001. ([cx-private#1565](https://github.com/cx-home/cx-private/issues/1565))
- Fixed: a program-shaped source containing invalid UTF-8 is now refused with a parse error naming the byte and exits 1, instead of being echoed as data at exit 0. ([cx-private#1567](https://github.com/cx-home/cx-private/issues/1567))
- Fixed: an atom the renderer writes, such as `:1.1` in an attribute, can now be read back by the program reader. ([cx-private#1575](https://github.com/cx-home/cx-private/issues/1575))
- Fixed: a prose body containing parentheses or commas now reads as prose in the program reader, as it already did in the data reader. ([cx-private#1576](https://github.com/cx-home/cx-private/issues/1576))
- Fixed: the contents of a `[| ... ]` block span, including a `|` or a digit-led run, now read the same in the program reader and the data reader. ([cx-private#1577](https://github.com/cx-home/cx-private/issues/1577))
- Fixed: a bare URL in an attribute value now reads as a string in both readers; write a CXPath in an attribute with a leading `$`. ([cx-private#1578](https://github.com/cx-home/cx-private/issues/1578))
- Fixed: prose bodies that start with `-` or end with `.` now read as prose in the program reader, matching the data reader. ([cx-private#1579](https://github.com/cx-home/cx-private/issues/1579))
- Fixed: `[$count $el/a/b]` and `[$first]` on a bare multi-step path now agree and follow the documented terminal-field unwrap; use `$a//x` or `$a/b/*` to count matches. ([cx-private#1580](https://github.com/cx-home/cx-private/issues/1580))
- Fixed: a rare crash (SIGSEGV, about 0.3% of runs at 12-way concurrency) in supervised workers is gone; environment clones no longer free memory while other threads collect. ([cx-private#1944](https://github.com/cx-home/cx-private/issues/1944))
- Fixed: a `::err` parameter now receives an error value, and `$process:run` completes inside an `on-signal` handler; an error-hook fault is now reported on stderr. ([cx-private#1953](https://github.com/cx-home/cx-private/issues/1953))
- Fixed: `[not X]` compiles again in the compiled and native backends, and `cx version` now reports whether the build is optimized. ([cx-private#1969](https://github.com/cx-home/cx-private/issues/1969))
- Fixed: a call passing an err value to an untyped parameter now answers the err in the compiled and native backends, as the interpreter does. ([cx-private#1971](https://github.com/cx-home/cx-private/issues/1971))
- The compiled backend now accepts `null`, element literals such as `[x a=1]` and the empty map `{}` in function bodies, and compiles attribute and child path steps. ([cx-private#1974](https://github.com/cx-home/cx-private/issues/1974))
- The compiled backend now compiles functions with typed, named, rest or defaulted parameters instead of silently leaving them to the interpreter. ([cx-private#1979](https://github.com/cx-home/cx-private/issues/1979))
- Fixed: a `def` with a destructuring parameter such as `($a, $b)` or `{x: $x}` now runs in the compiled backend instead of being refused, with the same results as the evaluator. ([cx-private#1980](https://github.com/cx-home/cx-private/issues/1980))
- Fixed: `[?else EXPR DEFAULT]` inside a `def` now runs in the compiled backend instead of being refused, with the same results as the evaluator. ([cx-private#1981](https://github.com/cx-home/cx-private/issues/1981))
- Fixed: `[?reduce]` with an operator's partial application as its step, such as `[using [- _ _]]`, now runs in the compiled backend instead of being refused. ([cx-private#1994](https://github.com/cx-home/cx-private/issues/1994))
- Fixed: a `[?fn]` lambda bound as a value and then called now runs in the compiled backend instead of being refused. ([cx-private#1998](https://github.com/cx-home/cx-private/issues/1998))
- Fixed: `[?map S [using FN]]` without `[par]` now runs in the compiled backend as the evaluator's lazy iterator instead of being refused. ([cx-private#1999](https://github.com/cx-home/cx-private/issues/1999))
- No change: a computed `[err]` already makes a run exit 1 with a stderr line naming its path, so the proposed `--errs=refuse` flag was withdrawn. ([cx-private#1062](https://github.com/cx-home/cx-private/issues/1062))
- Fixed: `[$map-get $m k default]` with three arguments now refuses CXER0100 in a compiled def as it does in the evaluator, instead of answering the default. ([cx-core-code#388](https://github.com/cx-home/cx-core-code/issues/388))
- Fixed: `=` now answers true for a map built by `[par]` and a plain map with equal members; `cx:canonical` and render agree on the two, and `cx:hash` refuses every iterator alike with CXER4117. ([cx-core-code#403](https://github.com/cx-home/cx-core-code/issues/403))
- Fixed: `=`, `!=` and `$eq` now answer the error when forcing a lazy operand fails, as `$count` does, instead of answering `false` or `true` at exit 0. ([cx-core-code#404](https://github.com/cx-home/cx-core-code/issues/404))
- Fixed: a builtin called with no arguments or one too few no longer ends the process with a V panic; each of the 579 affected names now answers `CXER0100` naming the builtin and the count it expects. ([cx-core-code#415](https://github.com/cx-home/cx-core-code/issues/415))
- Fixed: an effect directive in a part of an impure def that the compiled tree leaves to the walker no longer acts twice when the run falls back after it. ([cx-core-code#418](https://github.com/cx-home/cx-core-code/issues/418))
- Fixed: a wall-clock `[?sleep]` on a native build now sleeps to a monotonic deadline instead of counting 50 ms slices; `[?sleep 2s]` on a loaded machine takes about 2.0 s where it took 4.9 s. ([cx-core-code#428](https://github.com/cx-home/cx-core-code/issues/428))
- Fixed: a trailing path on `[?else]`, `[?if]`, `[?match]` or `[?let]` inside a def is no longer dropped by the compiled tree, which had given a wrong answer with no error. ([cx-core-code#430](https://github.com/cx-home/cx-core-code/issues/430))
- Fixed: with native code on, an impure def that writes a file from a fold's step no longer fails with `CXER0001` and leaves the file empty. ([cx-core-code#432](https://github.com/cx-home/cx-core-code/issues/432))
- Fixed: writes made by a `[?map]` step that a pure def runs inside an effectful compiled run are now logged, so a later fallback no longer fails with `CXER0001` or writes twice. ([cx-core-code#433](https://github.com/cx-home/cx-core-code/issues/433))
- Fixed: the wait between `[?retry]` attempts now runs to a monotonic deadline instead of counting 50 ms slices, so a 2 s delay no longer takes about 5.5 s on a loaded machine. ([cx-core-code#437](https://github.com/cx-home/cx-core-code/issues/437))
- Fixed: the fused statement scratch no longer keeps the addresses of unmapped memory in live permanent objects. ([cx-core-code#441](https://github.com/cx-home/cx-core-code/issues/441))
- Fixed: a module `[?const]` named inside a tuple literal in a library now reads the constant's value, as it does in the main program, instead of its bare name. ([cx-core-code#450](https://github.com/cx-home/cx-core-code/issues/450))
- Fixed: `$set:add` onto a grown string set no longer crashes the runtime; the nine atomic pointer stores in the chunked set store now carry a write barrier. ([cx-core-code#460](https://github.com/cx-home/cx-core-code/issues/460))
- Fixed: `[$median]`, `[$stddev]` and `[$percentile]` with no argument, or the bare word as data, now answer an err instead of ending the process with a V panic. ([cx-core-code#462](https://github.com/cx-home/cx-core-code/issues/462))
- Fixed: a `[?lib]` library with a bracket inside a raw or triple-quoted string now loads instead of being refused with `MODULE_PARSE` for a stray bracket; the sgf-parsing exercise passes 23 of 23 cases where it passed none. ([cx-core-code#478](https://github.com/cx-home/cx-core-code/issues/478))

#### Data format and conversion

- Added a columnar layout: shaped record lists are stored as Arrow columnar memory with chunks, validity, dictionary, decimal and nested columns, reading the same as the map form. ([cx-core-data#76](https://github.com/cx-home/cx-core-data/issues/76))
- CSV, JSON and SQLite rows can now be read into the columnar layout, with the CSV read split across cores; csv-aggregate on 100 MB peaks at 14 MB. ([cx-core-data#77](https://github.com/cx-home/cx-core-data/issues/77))
- The columnar layout now exchanges data with Arrow without copying, through the Arrow C Data Interface, and maps Arrow IPC files. ([cx-core-data#78](https://github.com/cx-home/cx-core-data/issues/78))
- The columnar layout now measures at or below pandas on time and peak memory for exact money, nested data without flattening, capabilities, load-time schemas and versioned table edits. ([cx-core-data#83](https://github.com/cx-home/cx-core-data/issues/83))
- Fixed: `ast_bin` no longer wraps the count of a container with 65,536 or more children and reads it back short; such containers use a wide encoding. ([cx-core-data#84](https://github.com/cx-home/cx-core-data/issues/84))
- Fixed: an Arrow file round trip no longer reads a bool column back as false on every row. ([cx-core-data#88](https://github.com/cx-home/cx-core-data/issues/88))
- Arrow import now accepts large utf8 columns, so a Parquet file written by polars can be read. ([cx-core-data#89](https://github.com/cx-home/cx-core-data/issues/89))
- Fixed: a bare fixed-point fraction such as `1.5` now round-trips as decimal without a needless `cx:attr-types` sidecar entry. ([cx-private#1585](https://github.com/cx-home/cx-private/issues/1585))
- Fixed: `cx --from=cx` now rejects invalid UTF-8 as a parse error instead of echoing the bad byte at exit 0, including into JSON output. ([cx-private#1723](https://github.com/cx-home/cx-private/issues/1723))
- Fixed: four classes of YAML parsing regressions and a gap in `yaml:parse-many` were corrected; a quoted flow-mapping key with its `:value` on the next line is still refused. ([cx-private#1881](https://github.com/cx-home/cx-private/issues/1881))
- `cx` can now read spreadsheets: reading 100,001 rows from an xlsx file takes about 0.19 s and 19 MB, against 1.23 s and 37 MB for openpyxl. ([cx-private#1983](https://github.com/cx-home/cx-private/issues/1983))
- Fixed: a typed table column no longer reads a cell that is not its type's spelling as a made-up value; for example `+` in a `::bool` column is now refused with CXER0290. ([cx-private#2024](https://github.com/cx-home/cx-private/issues/2024))
- No change: the `toml-test` case `float-0` was already passing on the current build after a float-parsing fix, so no further fix was needed. ([cx-private#1937](https://github.com/cx-home/cx-private/issues/1937))
- Fixed: the Arrow zero-copy release check no longer reads a re-carved span as the dropped column, so an imported array is reported released once its columns are collected; 0 failures in 60 loaded runs where the base failed 10 of 56. ([cx-core-data#100](https://github.com/cx-home/cx-core-data/issues/100))

#### Standard library

- Added `crypto:ecdh-shared-secret` for ECDH on P-256, P-384 and P-521; points off the curve are refused with CXER3700. ([cx-core-code#125](https://github.com/cx-home/cx-core-code/issues/125))
- Fixed: `crypto` chacha20-poly1305 now follows RFC 8439, so tags match other implementations and the RFC 7539 test vector. ([cx-core-code#126](https://github.com/cx-home/cx-core-code/issues/126))
- Fixed: `time:parse-rfc3339`, `parse-date` and `parse-duration` now refuse strings that are not valid RFC 3339 dates or ISO 8601 durations. ([cx-core-code#128](https://github.com/cx-home/cx-core-code/issues/128))
- Fixed: `time` zones now come from the IANA zoneinfo database, so daylight-saving transitions are correct for every year, and `list-timezones` lists the database's zones. ([cx-core-code#129](https://github.com/cx-home/cx-core-code/issues/129))
- `process:limits` and `process:set-limit` read and set resource limits such as open files, and `run`, `spawn` and `pipeline` take a `$limits` option for the child. ([cx-core-code#143](https://github.com/cx-home/cx-core-code/issues/143))
- Fixed: `io:walk` now enters each directory at most once, so a symlink cycle no longer repeats files, and `follow-links=false` yields a link without descending into it. ([cx-core-code#146](https://github.com/cx-home/cx-core-code/issues/146))
- `io:stat` now returns the file's `owner` and `group` names. ([cx-core-code#150](https://github.com/cx-home/cx-core-code/issues/150))
- Fixed: `env:username` now names the user the process runs as, not the login name of the session's terminal. ([cx-core-code#151](https://github.com/cx-home/cx-core-code/issues/151))
- Fixed: `process:run` inside an `env:on-signal` handler now runs to completion instead of being cut short with exit code 143. ([cx-core-code#154](https://github.com/cx-home/cx-core-code/issues/154))
- Added the `cx-stdlib/xlsx` module for reading and writing spreadsheet (.xlsx) files, with its own error codes CXER7500 to CXER7599. ([cx-core-code#157](https://github.com/cx-home/cx-core-code/issues/157))
- `xlsx` files written by cx are now smaller, close to XlsxWriter's size, because the writer emits dynamic-Huffman compressed blocks. ([cx-core-code#160](https://github.com/cx-home/cx-core-code/issues/160))
- Added `pivot` and unpivot over shaped record lists (long to wide and back); a 10-million-row pivot takes about 64 ms against 335 ms for pandas. ([cx-core-code#165](https://github.com/cx-home/cx-core-code/issues/165))
- Added window verbs over shaped record lists (rolling, expanding, rank, lag/lead, cumulative); a rolling mean over 10 million rows takes about 49 ms against about 3 s for pandas. ([cx-core-code#166](https://github.com/cx-home/cx-core-code/issues/166))
- Added `resample` and the as-of join over shaped record lists; on 10 million rows a daily resample takes about 21 ms and an as-of join about 126 ms. ([cx-core-code#167](https://github.com/cx-home/cx-core-code/issues/167))
- Added missing-value verbs over shaped record lists (is-missing, drop, fill forward, backward, constant, interpolate) and a skip-nulls aggregate option; a 10-million-row query takes 0.13 s against about 1.5 s for pandas. ([cx-core-code#168](https://github.com/cx-home/cx-core-code/issues/168))
- Fixed: with `unicode=true` the regex `\s` now matches all Unicode white space, including U+000B and U+0085; `unicode=false` stays ASCII. ([cx-core-code#172](https://github.com/cx-home/cx-core-code/issues/172))
- Fixed: a child started by `process:run`, `spawn` or `pipeline` no longer inherits the cx process's open file descriptors, so a `$limits {nofile: N}` child no longer aborts. ([cx-core-code#174](https://github.com/cx-home/cx-core-code/issues/174))
- `xlsx` can now write sheet protection (`protect: true`, no password) and unlocked columns (`locked: false`), so a template's header row can be locked in Excel. ([cx-core-code#175](https://github.com/cx-home/cx-core-code/issues/175))
- Fixed: an `xlsx` shared-formula follower cell now reads the master formula translated to its own cell, not the master's text. ([cx-core-code#181](https://github.com/cx-home/cx-core-code/issues/181))
- Fixed: `math:lcm` now accepts a bigint operand and answers exactly, as `math:gcd` does. ([cx-core-code#182](https://github.com/cx-home/cx-core-code/issues/182))
- Fixed: an instant from `time:from-unix` (and `from-unix-ms`, `parse-instant`, `instant-now`) is now read as its UTC datetime by every `time` verb. ([cx-core-code#183](https://github.com/cx-home/cx-core-code/issues/183))
- Added complex numbers to `math`: `[complex re=R im=I]` values with `math:complex`, `real`, `imag` and `c-add`, `c-sub`, `c-mul`, `c-div`, `c-abs`, `c-arg`, `c-conj`, `c-exp`, `c-log`, `c-sqrt`, `c-pow`. ([cx-core-code#184](https://github.com/cx-home/cx-core-code/issues/184))
- Added `cx-stdlib/ffi` to call C functions in process, with a fixed set of signatures; it needs the `--allow-ffi` grant, which no shorthand permission carries. ([cx-core-code#185](https://github.com/cx-home/cx-core-code/issues/185))
- Added `env:stack`, which answers the calls running on the current thread, innermost first, as `[frame fn= pos=]`. ([cx-core-code#186](https://github.com/cx-home/cx-core-code/issues/186))
- Added `io:truncate`, which cuts a handle's file at its current position (needs the write capability). ([cx-core-code#188](https://github.com/cx-home/cx-core-code/issues/188))
- Fixed: `i18n:plural-category` called with the locale first now refuses with an operand-kind error naming the argument; the verbs themselves were present. ([cx-core-code#191](https://github.com/cx-home/cx-core-code/issues/191))
- Fixed: `time:to-unix-ms` over `time:instant-now` now answers an int like it does over `now`, instead of refusing. ([cx-core-code#192](https://github.com/cx-home/cx-core-code/issues/192))
- `map:entries` now answers (key, value) pairs, so `[?for [in ($k, $v) [$map:entries $m]] ...]` walks a map's entries. ([cx-core-code#197](https://github.com/cx-home/cx-core-code/issues/197))
- Added `strings:strip-prefix` and `strings:strip-suffix`, which drop one known prefix or suffix. ([cx-core-code#198](https://github.com/cx-home/cx-core-code/issues/198))
- Added `env:write-error-line`, which writes one line to the program's own stderr without needing the write capability. ([cx-core-code#201](https://github.com/cx-home/cx-core-code/issues/201))
- Added `math:frexp` and `math:ldexp` for a float's mantissa and exponent. ([cx-core-code#204](https://github.com/cx-home/cx-core-code/issues/204))
- Fixed: `io:read-file` on `/dev/stdin` from a pipe now works instead of failing with `E_IO_NOT_FOUND`. ([cx-core-code#241](https://github.com/cx-home/cx-core-code/issues/241))
- Fixed: `cx-stdlib/time` on a host with no zoneinfo no longer answers past instants with today's rule or knows only twelve zones. ([cx-core-code#243](https://github.com/cx-home/cx-core-code/issues/243))
- Fixed: `io:open` at the open-file limit no longer reports `E_IO_NOT_FOUND` for a file that exists. ([cx-core-code#302](https://github.com/cx-home/cx-core-code/issues/302))
- Fixed: an io handle left open by an evaluation is now closed when `eval_code` ends, instead of leaking one descriptor per evaluation in long-lived hosts. ([cx-core-code#303](https://github.com/cx-home/cx-core-code/issues/303))
- Fixed: six checks that compared a module's source text with `'cx-stdlib/cx'` and never matched now work. ([cx-core-code#306](https://github.com/cx-home/cx-core-code/issues/306))
- `$math:sign`, `round`, `truncate`, `clamp` and `gcd` now answer exactly on decimal and bigint operands instead of refusing with CXER3002, matching `abs`, `floor`, `ceiling`, `min` and `max`. ([cx-private#1070](https://github.com/cx-home/cx-private/issues/1070))
- New `$set` module: `one`, `contains`, `union`, `intersection` and `difference` give set semantics over maps, refusing non-scalar members with CXER0100. ([cx-private#1173](https://github.com/cx-home/cx-private/issues/1173))
- `$set:closure` computes a fixed-point closure from a seed set and a step function, with `max-rounds` and `max-size` bounds and one refusal code when a bound is reached. ([cx-private#1174](https://github.com/cx-home/cx-private/issues/1174))
- Fixed: `stdlib/audit.cx` now writes its control-character check with the `\^@` escape instead of a raw NUL byte, so git no longer treats the module as binary. ([cx-private#1584](https://github.com/cx-home/cx-private/issues/1584))
- Fixed: `$connector:validate` no longer reports CXER6300 for a valid duration in the embed build, because the pure half of `time` is now available there. ([cx-private#1586](https://github.com/cx-home/cx-private/issues/1586))
- `$process:run`, `spawn` and pipelines accept a resource-limit option such as the open-file limit, and a refused limit raises CXER4010 before any child starts. ([cx-private#1948](https://github.com/cx-home/cx-private/issues/1948))
- `$process` can now report a child's user CPU time, system CPU time, peak memory and wall time, and `$process:rss` reads a running child's resident memory. ([cx-private#1949](https://github.com/cx-home/cx-private/issues/1949))
- Fixed: the options set on `[$http-client:client]` (`timeout`, `proxy`, `tls`, `headers`, `user-agent`, `max-body-bytes`, `follow-redirects`) now reach every request; only `base-url` was kept. ([cx-core-code#370](https://github.com/cx-home/cx-core-code/issues/370))
- Fixed: the HTTP options `raise-for-status`, `max-header-bytes` and `max-headers` now take effect: a non-2xx status answers CXER4533 carrying the response, and an oversized header block answers CXER4531. ([cx-core-code#372](https://github.com/cx-home/cx-core-code/issues/372))
- Fixed: `oidc:refresh` now accepts a refresh token resolved through `[?secret]` instead of refusing it with `E_OIDC_ARG_INVALID`. ([cx-core-code#374](https://github.com/cx-home/cx-core-code/issues/374))
- Fixed: a closed connection's handle and buffers are now released; a server kept about 5-7 KB for every connection it had accepted, for the life of the process. ([cx-core-code#377](https://github.com/cx-home/cx-core-code/issues/377))
- Fixed: `http:send` and `http:get` now send `Accept-Encoding: gzip` by default, so a server that compresses only on request answers compressed; a caller's own header is sent unchanged. ([cx-core-code#381](https://github.com/cx-home/cx-core-code/issues/381))
- Fixed: `re:find-from` now reads its position as a 1-based codepoint position, as the `re` spec says, so a match's own `start=` fed back finds that match. ([cx-core-code#401](https://github.com/cx-home/cx-core-code/issues/401))
- An element's text can now be scanned for a set of needles without building its string; the connector's per-call check of a 200-row page costs 0.05 M instructions where it cost 0.25 M. ([cx-core-code#457](https://github.com/cx-home/cx-core-code/issues/457))

#### Native compilation (`cx build --native`)

- Fixed: a cached native library loaded by a `[par]` worker no longer triggers a needless collection; the underlying fannkuch bimodal run time is tracked elsewhere. ([cx-core-code#145](https://github.com/cx-home/cx-core-code/issues/145))
- `cx build --native` now emits the column kernels; TPC-H query 1 at scale factor 1 runs in about 9.5 ms and 600 MB peak. ([cx-core-code#169](https://github.com/cx-home/cx-core-code/issues/169))
- Fixed: a native-compiled recursive def no longer truncates an array after an empty-array item (a use-after-free in the native free-name cache). ([cx-core-code#173](https://github.com/cx-home/cx-core-code/issues/173))
- Fixed: when a compiled run bails and the call re-runs on the walker, a closure's side effects no longer happen twice. ([cx-core-code#176](https://github.com/cx-home/cx-core-code/issues/176))
- Fixed: `cx build --native` no longer segfaults in its training run on TPC-H q5, q7 and q21. ([cx-core-code#257](https://github.com/cx-home/cx-core-code/issues/257))
- Fixed: `cx build --native` no longer gives wrong answers (seen on TPC-H q12) from a grouped pass that skipped `[where]` comparisons and the lookup-miss bail. ([cx-core-code#258](https://github.com/cx-home/cx-core-code/issues/258))
- Fixed: a native `[par]` map above the native bound could be handed the previous round's vector, giving wrong lookups. ([cx-core-code#266](https://github.com/cx-home/cx-core-code/issues/266))
- Fixed: a `def` with no answer shape now reliably turns native from the cache on its first call. ([cx-core-code#284](https://github.com/cx-home/cx-core-code/issues/284))
- Fixed: a native-built program no longer stops on an error that a `[?for]` yield or a list or record literal holds as an item; it keeps running, as the interpreter does. ([cx-core-code#304](https://github.com/cx-home/cx-core-code/issues/304))
- Fixed: a native effect's error held as an item in a scalar shape no longer ends the built program where the walker carries on. ([cx-core-code#305](https://github.com/cx-home/cx-core-code/issues/305))
- Fixed: `cx build --native` pivots programs now run within 2% of the interpreter's time and 5% of its memory instead of 100x slower, because the native binary reaches the column verbs. ([cx-core-code#307](https://github.com/cx-home/cx-core-code/issues/307))
- Fixed: `cx build --native --native-only` no longer sometimes writes no executable with "refused at self call"; 40 of 40 builds of binary-trees now succeed. ([cx-core-code#311](https://github.com/cx-home/cx-core-code/issues/311))
- Native `io:read-bytes` and `bytes:to-string-utf8` no longer cost a function call per byte, speeding up reading large binary inputs such as reverse-complement's 254 MB file. ([cx-core-code#315](https://github.com/cx-home/cx-core-code/issues/315))
- Native compilation now accepts a `[?for]` over a sequence of strings, so fasta, k-nucleotide, regex-redux and reverse-complement no longer fall back to the interpreter. ([cx-private#1959](https://github.com/cx-home/cx-private/issues/1959))
- Native compilation now accepts `[?match]` on a string scrutinee, so k-nucleotide's per-line dispatch is compiled instead of falling back to the interpreter. ([cx-private#1960](https://github.com/cx-home/cx-private/issues/1960))
- Native compilation now accepts `$array:windows` over an array of strings, so k-nucleotide's k-mer count compiles. ([cx-private#1961](https://github.com/cx-home/cx-private/issues/1961))
- Native compilation now accepts `[?str "... {hole} ..."]` string templates with string, int and bool holes, so regex-redux's report functions compile natively. ([cx-private#1962](https://github.com/cx-home/cx-private/issues/1962))
- Native compilation now accepts sequence literals of ints and other previously unsupported argument kinds, passing them as opaque values, so binary-trees and reverse-complement compile. ([cx-private#1963](https://github.com/cx-home/cx-private/issues/1963))
- The compiled backend now accepts `[?zip]` used as a value, so fasta, k-nucleotide, regex-redux and reverse-complement functions using it are no longer refused. ([cx-private#1964](https://github.com/cx-home/cx-private/issues/1964))
- The compiled backend now accepts `[?map]` and for-comprehensions used as values, so k-nucleotide and regex-redux compile whole. ([cx-private#1965](https://github.com/cx-home/cx-private/issues/1965))
- The compiled backend now accepts a sequence literal inside a function body, so binary-trees compiles. ([cx-private#1966](https://github.com/cx-home/cx-private/issues/1966))
- Native compilation now accepts a float hole in `[?str]`, rendering it identically to the interpreter. ([cx-private#1967](https://github.com/cx-home/cx-private/issues/1967))
- Native compilation now accepts `$re` verbs such as `re:find-all` and `re:group` on a compiled regex or match, so regex-redux and reverse-complement compile natively. ([cx-private#1968](https://github.com/cx-home/cx-private/issues/1968))
- Native compilation now accepts `[$string X]` for every argument shape (numbers, strings, bools, records, sequences, arrays). ([cx-private#1972](https://github.com/cx-home/cx-private/issues/1972))
- Native compilation now accepts `=` and `!=` over records and opaque values, with the same answers as the interpreter. ([cx-private#1973](https://github.com/cx-home/cx-private/issues/1973))
- Native compilation now accepts sequence literals of mixed item shapes and keyword literals, with the same answers as the interpreter. ([cx-private#1975](https://github.com/cx-home/cx-private/issues/1975))
- Native compilation now accepts module verb calls such as `map:put` and path steps over opaque values (elements, empty maps, keywords, null, sets). ([cx-private#1976](https://github.com/cx-home/cx-private/issues/1976))
- Fixed: native builds now handle `[$count X]` and the truth of an opaque value, so arithmetic and `[not]`/`[and]`/`[or]` over them work instead of being refused. ([cx-private#1982](https://github.com/cx-home/cx-private/issues/1982))
- Fixed: native builds now render a `[?str]` hole over an opaque value the way the evaluator does, instead of refusing the function. ([cx-private#1991](https://github.com/cx-home/cx-private/issues/1991))
- Fixed: native builds now run `[?else E D]` over a value that may be absent, an opaque value or a sequence, instead of refusing the function. ([cx-private#1992](https://github.com/cx-home/cx-private/issues/1992))
- Fixed: native builds now run arithmetic and comparison operators with an opaque operand beside an int or float instead of refusing the function. ([cx-private#1993](https://github.com/cx-home/cx-private/issues/1993))
- Fixed: native builds no longer refuse a caller of a recursive pure `def`; the recursive call now goes through the evaluator. ([cx-private#1995](https://github.com/cx-home/cx-private/issues/1995))
- Fixed: native builds now run `[?to-array [?map ... [par]]]` inside an inlined `def` instead of refusing the caller. ([cx-private#1996](https://github.com/cx-home/cx-private/issues/1996))
- Fixed: native builds now run `[$pow A B]` over two ints with the evaluator's exact integer result instead of refusing the function. ([cx-private#1997](https://github.com/cx-home/cx-private/issues/1997))
- Fixed: native builds now handle functions holding `[?fn]` values, local closure calls, `[?map]`, `[?zip]`, `[?take]`, `[?drop]`, `[?chunks]` and `[?to-sequence]` instead of refusing them whole. ([cx-private#2000](https://github.com/cx-home/cx-private/issues/2000))
- Fixed: native builds now run `[?reduce]` over an empty or mixed-kind array instead of refusing the function. ([cx-private#2001](https://github.com/cx-home/cx-private/issues/2001))
- Fixed: the training run of `cx build --native` now reads the build's standard input, so a program that reads stdin trains on its real input. ([cx-private#2013](https://github.com/cx-home/cx-private/issues/2013))
- Fixed: `cx-columnar build --native` now links the columnar kit, and a build against the plain kit is refused at build time instead of exiting 0. ([cx-private#2025](https://github.com/cx-home/cx-private/issues/2025))
- `cx build --native --native-only` and `CX_NATIVE_STRICT=1|list` now name every def or top-level form that ran outside native code, and fail if any did. ([cx-private#2045](https://github.com/cx-home/cx-private/issues/2045))
- The ten Benchmarks Game programs now build with `cx build --native` with no fallback to the evaluator, and their output matches the interpreter. ([cx-private#2046](https://github.com/cx-home/cx-private/issues/2046))
- `cx pivots` TPC-H q1-q22 and the H2O group-by and join queries now build natively with no fallback to the evaluator. ([cx-private#2047](https://github.com/cx-home/cx-private/issues/2047))
- The store client and the fabric client now build with `cx build --native` with no fallback to the evaluator. ([cx-private#2048](https://github.com/cx-home/cx-private/issues/2048))
- The full conformance corpus now passes under the native tier, with exact error positions and purity tracking. ([cx-private#2049](https://github.com/cx-home/cx-private/issues/2049))
- A running script's hot pure functions are now compiled with tcc in tens of milliseconds and loaded in-process, then replaced by an optimized build in the background. ([cx-private#2050](https://github.com/cx-home/cx-private/issues/2050))
- Native code now does arithmetic on known numbers without a tag check per operation, bringing n-body to Go's time. ([cx-private#2051](https://github.com/cx-home/cx-private/issues/2051))
- Fixed: a native build of fasta no longer exits with CXER0001 after `io:open`; its output now matches the evaluator's byte for byte. ([cx-private#2055](https://github.com/cx-home/cx-private/issues/2055))
- Fixed: `make cli-order` now lists a built program's start-up functions from a training run instead of a hand-kept list. ([cx-private#2063](https://github.com/cx-home/cx-private/issues/2063))
- Fixed: a program built with `cx build --native` no longer crashes with a segmentation fault on about one run in thirty in a grouped aggregation query. ([cx-private#2079](https://github.com/cx-home/cx-private/issues/2079))
- Fixed: a `cx build --native --native-only` executable of reverse-complement no longer falls back to the compiled tree on a 254 MB input; it runs about 3.5x faster there. ([cx-private#2081](https://github.com/cx-home/cx-private/issues/2081))
- Native-built regex-redux now runs faster than the interpreted run (35.8 ms against 37.0 ms) instead of slower (75 ms against 64 ms). ([cx-private#2085](https://github.com/cx-home/cx-private/issues/2085))
- Native compilation no longer code-signs every generated library through an external process, which stalled the machine under parallel runs; it now uses an in-memory compiler tier. ([cx-private#2088](https://github.com/cx-home/cx-private/issues/2088))
- Fixed: a cx process that exits while native builds are still running no longer leaves temp files in the native cache or orphaned compiler processes. ([cx-private#2089](https://github.com/cx-home/cx-private/issues/2089))
- Fixed: a program that ends while the native tier is writing its cache files no longer leaves stray temp `.c` files in the native cache. ([cx-private#2097](https://github.com/cx-home/cx-private/issues/2097))
- Fixed: a native-built program that calls `time:monotonic-now` inside an `?async` store writer no longer refuses at run time; it answers the same as the interpreter. ([cx-private#2101](https://github.com/cx-home/cx-private/issues/2101))
- Native mandelbrot now runs in 459.9 ms against 472.2 ms for the Go program at 16,000, 13.1x faster than before, and is level with Go at 2,000; the `[par]` loop keeps its worker pool and builds each row once. ([cx-private#2119](https://github.com/cx-home/cx-private/issues/2119))
- Fixed: a `cx build --native` executable no longer runs build-time code for a library whose run-time bytes differ; both build modes now carry the library's bytes and give the same answer. ([cx-core-code#358](https://github.com/cx-home/cx-core-code/issues/358))
- Fixed: a server's first requests no longer stall for seconds while freshly built native libraries load from a large cache directory; the cache is now split into 256 subdirectories. ([cx-core-code#359](https://github.com/cx-home/cx-core-code/issues/359))
- Fixed: a program run under dense collection in the native tier now peaks at 29 MB, level with the evaluator, where it reached 39 MB. ([cx-core-code#360](https://github.com/cx-home/cx-core-code/issues/360))
- Fixed: a warm run no longer builds or freshly loads native libraries; the third run of a program on a kept cache adds 0 files and starts 0 compiler processes. ([cx-core-code#363](https://github.com/cx-home/cx-core-code/issues/363))
- Fixed: the native sum of a joined comprehension on x86-64 is back inside its bound of 1.5 times the interpreter's time plus 2 ms; the test passes 10 of 10 on x86-64 and arm64. ([cx-core-code#364](https://github.com/cx-home/cx-core-code/issues/364))
- Fixed: with the native tier on, a connector HTTP walk now runs within 2 % of the same walk with `CX_NATIVE=0`; it was about 2x slower a page. ([cx-core-code#371](https://github.com/cx-home/cx-core-code/issues/371))
- Fixed: a run that exits while the native tier is still compiling a unit no longer leaves that unit's C source in the cache. ([cx-core-code#382](https://github.com/cx-home/cx-core-code/issues/382))
- With the native tier on, a connector walk's own peak memory is now 0.8 MB above the same walk with `CX_NATIVE=0`; the gap was about 12 MB. ([cx-core-code#386](https://github.com/cx-home/cx-core-code/issues/386))
- The native tier now loads a batch of compiled units as one image instead of one library a unit; 40 units cost about 400 KB resident, where 42 images cost about 2.6 MB. ([cx-core-code#394](https://github.com/cx-home/cx-core-code/issues/394))
- A 40-unit program's load phase with the native tier on now peaks within 2 MB of the same run with `CX_NATIVE=0`; it peaked 5.8-7.5 MB over. ([cx-core-code#395](https://github.com/cx-home/cx-core-code/issues/395))
- Fixed: a cold `[par]` run in a build that carries the in-memory C compiler now peaks within its bound of the warm run; the in-memory build added about 5 MB to the cold run's peak. ([cx-core-code#398](https://github.com/cx-home/cx-core-code/issues/398))
- Fixed: a long-lived process that loads the same by-path module again and again no longer keeps every load's native units, which cost about 9 MB a load of a hot 300-def module. ([cx-core-code#400](https://github.com/cx-home/cx-core-code/issues/400))
- Fixed: a `cx build --native` executable of a program that regrows an element in a loop now runs within 5 % of the evaluator (1.036x at 200,000 rows, 1.015x at 1,000,000); it ran 1.15x. ([cx-core-code#406](https://github.com/cx-home/cx-core-code/issues/406))
- Fixed: in a built executable, an effect made in a walker-run part of a native impure def no longer happens twice when the native run falls back. ([cx-core-code#419](https://github.com/cx-home/cx-core-code/issues/419))
- Fixed: a built executable no longer stops with an internal error when an impure def makes an effect call and then a closure in a walker-run part calls another impure def. ([cx-core-code#420](https://github.com/cx-home/cx-core-code/issues/420))
- Fixed: a built executable no longer runs an impure def's effects twice when an `[?else]` in a walker-run part catches a refused effect call. ([cx-core-code#421](https://github.com/cx-home/cx-core-code/issues/421))
- Fixed: `cx build --native --native-only` writes an executable again for all ten benchmark programs; a call such as `strings:to-int` is no longer counted as running outside native code. ([cx-core-code#423](https://github.com/cx-home/cx-core-code/issues/423))
- Fixed: a pure `[par]` fan-out inside a native impure def is no longer refused by the walker-hole guard, which had made spectral-norm 2.2x to 4.2x slower. ([cx-core-code#440](https://github.com/cx-home/cx-core-code/issues/440))
- Fixed: the native cache folder is now bounded at `CX_NATIVE_CACHE_MAX` files (default 40,000), and per-process `.c` files are removed after an exit or a failed compile. ([cx-core-code#448](https://github.com/cx-home/cx-core-code/issues/448))
- Fixed: an impure call inside a `[par]` map in a native build no longer acts twice when the compiled run bails; the count read 4 of 4 in 60,120 runs and 1,000 fresh builds. ([cx-core-code#467](https://github.com/cx-home/cx-core-code/issues/467))
- Fixed: a stored host-bound mark in the native cache no longer turns native code off for a body that compiles on a clean cache, and a mark a running program wrote no longer changes what a later build links. ([cx-core-code#472](https://github.com/cx-home/cx-core-code/issues/472))
- Fixed: on the connector sync row the native tier as shipped no longer runs behind `CX_NATIVE=0`; at 12,000 records it reads 1.0105x the time and 1.0291x the peak memory. ([cx-core-code#473](https://github.com/cx-home/cx-core-code/issues/473))

#### Performance and memory

- An idle cx program now uses about 12 MB (`cx -e 1`), down from about 49 MB peak. ([cx-core-code#63](https://github.com/cx-home/cx-core-code/issues/63))
- A tight `[?loop]` now runs compiled: a step takes about 85 ns, down from about 300 ns. ([cx-core-code#64](https://github.com/cx-home/cx-core-code/issues/64))
- Fixed: a `[?for]` whose value is discarded no longer holds every item; 3 million items now peak at 13.7 MB instead of 299 MB. ([cx-core-code#123](https://github.com/cx-home/cx-core-code/issues/123))
- The `doubleselect` test at 100,000 workers now peaks at about 23 MB, on par with Python (down from 75-150 MB). ([cx-core-code#133](https://github.com/cx-home/cx-core-code/issues/133))
- `io:read-file-bytes` on a 1 MB file now costs about 2.3 MB of extra memory, down from 11.2 MB. ([cx-core-code#140](https://github.com/cx-home/cx-core-code/issues/140))
- A file of 5,000 one-line defs now loads in about 55 ms, faster than the Python equivalent (68 ms). ([cx-core-code#142](https://github.com/cx-home/cx-core-code/issues/142))
- `crypto:jwt-verify` on an ES256 token now takes about 0.7 ms per call, down from about 21 ms. ([cx-core-code#156](https://github.com/cx-home/cx-core-code/issues/156))
- A comprehension over shaped record lists now runs as fused column-at-a-time passes (where, yield, group-by, joins, order-by), with results byte-identical to the interpreter. ([cx-core-code#161](https://github.com/cx-home/cx-core-code/issues/161))
- The 22 TPC-H queries now run as cx comprehensions over scale-factor-1 tables, with the decimal, date and column kernels they need. ([cx-core-code#163](https://github.com/cx-home/cx-core-code/issues/163))
- `$join` over shaped record lists now supports inner, left, right, outer, semi and anti joins on one or several keys, about 20 ms on a 10-million-row join against 270 ms for pandas. ([cx-core-code#164](https://github.com/cx-home/cx-core-code/issues/164))
- `k-nucleotide` at the official size now peaks at about 1.5 GB instead of dying at 31-44 GB; `strings:windows` was rewritten, and the remaining collector retention is tracked in the V compiler issue. ([cx-core-code#177](https://github.com/cx-home/cx-core-code/issues/177))
- `strings:find` and `find-from` no longer decode the whole string into a rune array on each call, removing a roughly 4-bytes-per-character memory cost. ([cx-core-code#217](https://github.com/cx-home/cx-core-code/issues/217))
- `strings:replace`, `upper` and `lower` no longer copy their result twice, cutting peak memory to about the size of the result. ([cx-core-code#218](https://github.com/cx-home/cx-core-code/issues/218))
- `strings:rfind`, `find-all` and `count` no longer decode the whole string into a rune array on each call. ([cx-core-code#219](https://github.com/cx-home/cx-core-code/issues/219))
- The `strings:is-*` predicates and `split-lines` no longer decode non-ASCII text into a rune array to walk it once. ([cx-core-code#220](https://github.com/cx-home/cx-core-code/issues/220))
- `strings:trim`, `trim-chars`, `split-whitespace` and `escape-html`/`unescape-html` no longer decode and rebuild the string rune by rune, saving about 5x the string per call. ([cx-core-code#221](https://github.com/cx-home/cx-core-code/issues/221))
- `strings:upper`, `lower` and case folding on non-ASCII text no longer build a 4x rune array first, saving about 9x the input per call. ([cx-core-code#222](https://github.com/cx-home/cx-core-code/issues/222))
- `strings:pad`, `center` and format width no longer decode the whole string to count it, and `capitalize` and `swap-case` copy it once. ([cx-core-code#223](https://github.com/cx-home/cx-core-code/issues/223))
- `strings:translate` on non-ASCII text no longer decodes the whole subject or copies its answer twice, using far less memory per call. ([cx-core-code#224](https://github.com/cx-home/cx-core-code/issues/224))
- `strings:title` no longer decodes the whole string or allocates per lowercased character. ([cx-core-code#226](https://github.com/cx-home/cx-core-code/issues/226))
- The `ft` Porter2 stemmer builds its suffix tables once instead of on every word it stems. ([cx-core-code#227](https://github.com/cx-home/cx-core-code/issues/227))
- A bare `null` in value position is now read directly instead of running the full dispatch chain, saving about 1.3 µs per read in every impure body. ([cx-core-code#230](https://github.com/cx-home/cx-core-code/issues/230))
- `[?chunks]` in place no longer keeps up to 4,096 chunks alive, so a chunked stream no longer holds the whole input. ([cx-core-code#231](https://github.com/cx-home/cx-core-code/issues/231))
- Compiled `[?take]`, `[?drop]` and `[?chunks]` over an in-place `[$range]` no longer materialize the range, which took 334 MB at 4,000,000. ([cx-core-code#232](https://github.com/cx-home/cx-core-code/issues/232))
- A collected `[?for]` over 3,000,000 strings now uses less memory (it peaked at 1.40x Python's), and an unknown-callable error in a loop no longer costs time proportional to the number of definitions. ([cx-core-code#233](https://github.com/cx-home/cx-core-code/issues/233))
- Fixed a memory regression in the interpreted 100 MB CSV aggregate, whose peak RSS had grown from 13.50 to 14.53 MB. ([cx-core-code#236](https://github.com/cx-home/cx-core-code/issues/236))
- Reading 10,000,000 records with `csv:rows` is now measured against Python's `csv` module for time and peak memory. ([cx-core-code#242](https://github.com/cx-home/cx-core-code/issues/242))
- An executable made by `cx build` now holds only the program's import closure, bringing start-up time and idle memory to parity with Python. ([cx-core-code#267](https://github.com/cx-home/cx-core-code/issues/267))
- An executable made by `cx build --native` now holds only the program's import closure, bringing start-up time and idle memory to parity with the Go equivalent. ([cx-core-code#268](https://github.com/cx-home/cx-core-code/issues/268))
- `cx pivots` interpreted is now benchmarked on the H2O group-by q1–q10 and join q1–q5 queries against Python 3.12 with pandas. ([cx-core-code#269](https://github.com/cx-home/cx-core-code/issues/269))
- `cx pivots` native is now benchmarked on the H2O group-by q1–q10 and join q1–q5 queries against the best of DuckDB and polars. ([cx-core-code#270](https://github.com/cx-home/cx-core-code/issues/270))
- `cx pivots` interpreted is now benchmarked on TPC-H q1–q22 at scale factor 1 against Python 3.12 with pandas. ([cx-core-code#272](https://github.com/cx-home/cx-core-code/issues/272))
- `cx pivots` native is now benchmarked on TPC-H q1–q22 at scale factor 1 against the best of DuckDB and polars. ([cx-core-code#273](https://github.com/cx-home/cx-core-code/issues/273))
- A chain of relay workers over rendezvous channels now uses less memory, which had peaked at 1.69–1.76x Python's at 4,000 and 10,000 workers. ([cx-core-code#293](https://github.com/cx-home/cx-core-code/issues/293))
- The outermost compiled run's 16 KB stack scrub no longer runs on every walker-driven step, removing a 55 % CPU cost in `sql-roundtrips`. ([cx-core-code#296](https://github.com/cx-home/cx-core-code/issues/296))
- `fannkuch-redux` 12 under `[par 28]` was measured at 13.4x Python's time and 22.5x its peak memory and was targeted for improvement. ([cx-core-code#297](https://github.com/cx-home/cx-core-code/issues/297))
- The `pivot` and `unpivot` verbs were measured against pandas (unpivot 1e5 x 100 at 12.8x, pivot 1e7 at 3.2x) and targeted for improvement. ([cx-core-code#298](https://github.com/cx-home/cx-core-code/issues/298))
- The `resample` and as-of join verbs were measured against pandas (as-of join 1e7 at 3.0x) and targeted for improvement. ([cx-core-code#299](https://github.com/cx-home/cx-core-code/issues/299))
- ES256 `jwt-verify` was measured at 8.2x the per-call time of PyJWT with cryptography and targeted for improvement. ([cx-core-code#300](https://github.com/cx-home/cx-core-code/issues/300))
- The interpreter now runs n-body and fasta at or faster than Python 3.12 (n-body 0.96x, fasta 0.75x of Python's time). ([cx-core-code#308](https://github.com/cx-home/cx-core-code/issues/308))
- `cx pivots` has a vectorised multi-core column engine; `cx build --native` binaries now match or beat DuckDB and polars on TPC-H and H2O (22 of 22 and 15 of 15 queries). ([cx-core-code#309](https://github.com/cx-home/cx-core-code/issues/309))
- `cx pivots` as-of join with `cx build --native` now takes about 0.58x of polars' time (58 ms against 101 ms) and 0.61x of its memory. ([cx-core-code#310](https://github.com/cx-home/cx-core-code/issues/310))
- Fixed: a chain written in place inside a `def` body is no longer copied, removing a 9 MB allocation overrun in the join-in-place case. ([cx-core-code#312](https://github.com/cx-home/cx-core-code/issues/312))
- Fixed: grouping with `group-by` no longer holds 69 MB and 966 MB marked; it now stays within 60 MB and 50 MB. ([cx-core-code#313](https://github.com/cx-home/cx-core-code/issues/313))
- `cx build --native` `[par]` programs now use no more than 1.05x the memory of Go with the same number of workers, from 1 to 18 workers. ([cx-core-code#323](https://github.com/cx-home/cx-core-code/issues/323))
- Native `w26.cx` row building now runs at the same speed as the interpreter's row walker (about 1.0x) and uses about 0.64x of its memory at 1M and 10M rows. ([cx-core-code#324](https://github.com/cx-home/cx-core-code/issues/324))
- Fixed: a server's join cache no longer keeps up to 64 join sources alive between queries, so its memory no longer ratchets up. ([cx-core-code#326](https://github.com/cx-home/cx-core-code/issues/326))
- Fixed: a `GROUP BY` on a bool column now stays in the fast fused column pass instead of costing 415 ms and about 1 GB on 1,000,000 rows. ([cx-core-code#329](https://github.com/cx-home/cx-core-code/issues/329))
- Fixed: fused column passes now release their closures; a grouped join repeated 200 times holds 44 MB marked instead of 113 MB. ([cx-core-code#330](https://github.com/cx-home/cx-core-code/issues/330))
- `cx pivots` on one core now matches or beats the best of DuckDB and polars on all 15 H2O group-by and join queries, within 2% on time and 5% on memory. ([cx-core-code#339](https://github.com/cx-home/cx-core-code/issues/339))
- Fixed: the compact kernel tier now runs when the native tier is on, so a `def` that native code does not answer is no longer about 3x slower than with `CX_NATIVE=0`. ([cx-core-code#342](https://github.com/cx-home/cx-core-code/issues/342))
- Fixed: the inline float-field step no longer runs 2x slower in the corpus run than from the command line on Linux arm64. ([cx-core-code#344](https://github.com/cx-home/cx-core-code/issues/344))
- Appending to or setting an element of an immutable collection in a loop is no longer quadratic: large collections use a chunked vector with structural sharing. ([cx-core-data#44](https://github.com/cx-home/cx-core-data/issues/44))
- The CX in-memory representation now matches Python 3.12 on time and peak memory for CSV and JSON ingest, instead of costing 112x (JSON) and 50x (XML) of input size. ([cx-core-data#46](https://github.com/cx-home/cx-core-data/issues/46))
- A document's address is now hashed without re-parsing its own rendering, cutting journal append instructions by 15% and `put-doc` by 9%. ([cx-core-data#74](https://github.com/cx-home/cx-core-data/issues/74))
- Decimal values are now held as a fixed-point number, so decimal add, subtract, multiply, divide and compare no longer parse and render string images. ([cx-core-data#75](https://github.com/cx-home/cx-core-data/issues/75))
- `cx_node_hash_doc` is now about 2.5x faster, hashing a child-element row in about 6.5 microseconds instead of 17. ([cx-core-data#81](https://github.com/cx-home/cx-core-data/issues/81))
- The CX writer no longer allocates per element; a child-element record now hashes within 1.17x of the same values as attributes (was 2.6x). ([cx-core-data#82](https://github.com/cx-home/cx-core-data/issues/82))
- A wide map with int keys now keeps one int-keyed index, costing under 32 bytes per entry instead of about 345. ([cx-core-data#87](https://github.com/cx-home/cx-core-data/issues/87))
- A store write no longer renders and re-parses its document when an attribute is a decimal; the fast address path now accepts decimal attributes. ([cx-core-data#94](https://github.com/cx-home/cx-core-data/issues/94))
- `emit_ast_bin` now allocates at most about 2x the image it returns, down from about 9x. ([cx-core-data#97](https://github.com/cx-home/cx-core-data/issues/97))
- Fixed: `put-docs` with attribute-shaped records no longer costs about 10-13% more user CPU after the direct-emit change. ([cx-core-data#98](https://github.com/cx-home/cx-core-data/issues/98))
- A two-element array now costs about 51 bytes against CPython's 64-byte tuple, so binary-trees no longer starts out 1.37x Python's memory. ([cx-core-data#99](https://github.com/cx-home/cx-core-data/issues/99))
- The interpreted build's multi-core and memory cells now meet Python 3.12's on the examples ledger. ([cx-examples#15](https://github.com/cx-home/cx-examples/issues/15))
- A tight interpreted loop of 20 million steps now runs in 0.63 s against Python 3.12's 0.89 s, with less peak memory. ([cx-examples#23](https://github.com/cx-home/cx-examples/issues/23))
- `[par]` k-nucleotide over 25,000,000 bases now takes 30.7 s, 2.7x faster than Python 3.12, and no longer runs slower than serial. ([cx-examples#242](https://github.com/cx-home/cx-examples/issues/242))
- The ten benchmark programs at official size now finish in the interpreter; for example mandelbrot 16000 peaks at about 13 MB across 28 `[par]` workers. ([cx-examples#249](https://github.com/cx-home/cx-examples/issues/249))
- Fixed: fasta at 25,000,000 no longer holds 25 GB; it now runs in 17.3 s (0.80x of Python 3.12) with about 14 MB resident. ([cx-examples#285](https://github.com/cx-home/cx-examples/issues/285))
- csv-aggregate on a 100 MB CSV with `csv:rows` now takes 0.53 s against Python 3.12's 2.59 s. ([cx-examples#291](https://github.com/cx-home/cx-examples/issues/291))
- csv-aggregate peak memory on a 100 MB CSV is now 14.1 MB, level with Python 3.12's 14.1 MB. ([cx-examples#292](https://github.com/cx-home/cx-examples/issues/292))
- The http-json-echo example at 128 connections now serves more requests per second than Python 3.12 (1.42x). ([cx-examples#293](https://github.com/cx-home/cx-examples/issues/293))
- The http-json-echo example at 10,000 connections now serves 2.1x the requests per second of Python 3.12. ([cx-examples#294](https://github.com/cx-home/cx-examples/issues/294))
- json-codec parse of a 1 KB document now runs ahead of Python 3.12 (1.10x on time). ([cx-examples#296](https://github.com/cx-home/cx-examples/issues/296))
- json-codec serialize of a 1 KB document now runs ahead of Python 3.12 (1.32x on time). ([cx-examples#297](https://github.com/cx-home/cx-examples/issues/297))
- json-codec parse of a 1 MB document now runs 1.28x as fast as Python 3.12. ([cx-examples#298](https://github.com/cx-home/cx-examples/issues/298))
- json-codec serialize of a 1 MB document now runs 1.80x as fast as Python 3.12. ([cx-examples#299](https://github.com/cx-home/cx-examples/issues/299))
- json-codec peak memory on a 1 MB document is now about 1.11x better than Python 3.12 (29.7 MB against 33.0 MB). ([cx-examples#300](https://github.com/cx-home/cx-examples/issues/300))
- sql-roundtrips primary-key SELECT on SQLite now runs about as fast as Python 3.12; the remaining gap is SQLite's own locking. ([cx-examples#301](https://github.com/cx-home/cx-examples/issues/301))
- sql-roundtrips single-row INSERT in a transaction on SQLite now runs about 2x as fast as Python 3.12. ([cx-examples#302](https://github.com/cx-home/cx-examples/issues/302))
- sql-roundtrips peak memory is now level with Python 3.12 on the SQLite example. ([cx-examples#303](https://github.com/cx-home/cx-examples/issues/303))
- Rendering a 50-row HTML page with the template-render example now runs 1.34x as fast as Python 3.12. ([cx-examples#304](https://github.com/cx-home/cx-examples/issues/304))
- template-render peak memory is now 1.47x better than Python 3.12 (16.1 MB against 23.6 MB). ([cx-examples#305](https://github.com/cx-home/cx-examples/issues/305))
- The http-json-echo example at 10,000 connections now serves about 110,000 requests per second, 52% more than the earlier pin. ([cx-examples#369](https://github.com/cx-home/cx-examples/issues/369))
- http-json-echo peak memory at 10,000 connections fell from 357 MB to 95 MB (73% less) against the earlier pin. ([cx-examples#371](https://github.com/cx-home/cx-examples/issues/371))
- Reading and writing a 5x200,000-row xlsx with `xlsx:rows` is now ahead of Python on both time and memory. ([cx-examples#402](https://github.com/cx-home/cx-examples/issues/402))
- Parsing xlsx sheets in parallel with `[par max]` now meets the Python process-pool baseline on memory and throughput. ([cx-examples#403](https://github.com/cx-home/cx-examples/issues/403))
- Fixed: json-codec emit no longer regresses; 1 MB emit is up 35% (237 to 320 MB/s) and 1 KB emit up 25%. ([cx-examples#404](https://github.com/cx-home/cx-examples/issues/404))
- New `connector:session` holds one connection for a database gateway across a delivery instead of opening one per call, avoiding about 17 ms of connect cost per upsert. ([cx-platform-connector#39](https://github.com/cx-home/cx-platform-connector/issues/39))
- Fabric `receive` now reads a stream a window at a time, so draining 8,000 entries takes about 1 second instead of 49 seconds. ([cx-platform-fabric#8](https://github.com/cx-home/cx-platform-fabric/issues/8))
- The transient plane matches or beats NATS core on fan-out latency, messages per second, latest-wins delivery and memory. ([cx-platform-fabric#11](https://github.com/cx-home/cx-platform-fabric/issues/11))
- Fixed: the TLS listener no longer wakes every reactor on each connection; TLS rows now read ahead of Python's. ([cx-platform-net#25](https://github.com/cx-home/cx-platform-net/issues/25))
- An HTTPS server in cx now handles about 96,500 requests per second on one reactor, about 3x Python's single worker, with lower p99. ([cx-platform-net#26](https://github.com/cx-home/cx-platform-net/issues/26))
- A cx listener's connection queue now follows the system limit instead of a fixed 128, and TLS rows run within 2% of Python or better. ([cx-platform-net#29](https://github.com/cx-home/cx-platform-net/issues/29))
- The bulk historical load now runs at or above Python's rows per second on all eight measured rows, with peak memory at or under Python's. ([cx-platform-reference#15](https://github.com/cx-home/cx-platform-reference/issues/15))
- A measured comparison of the cx store against MongoDB, MarkLogic and PostgreSQL JSONB on one node is published; each row where cx trails became its own issue. ([cx-platform-reference#22](https://github.com/cx-home/cx-platform-reference/issues/22))
- Store concurrent-write throughput under the per-handle op-lock was measured and improved in a native build, and the card row now passes. ([cx-platform-store#17](https://github.com/cx-home/cx-platform-store/issues/17))
- `list-aliases` now takes a `{prefix: P}` option, listing 500,000 of 1.5M aliases 6.7x faster at half the peak memory of a full listing. ([cx-platform-store#22](https://github.com/cx-home/cx-platform-store/issues/22))
- The store's default full durability now matches SQLite with fullfsync on a single-writer put loop, about 194 puts/s each, instead of costing 15-30x. ([cx-platform-store#25](https://github.com/cx-home/cx-platform-store/issues/25))
- A new bulk write, `put-docs` with aliases, loads about 600,000 rows/s in a native build, on par with MongoDB, using one commit per batch. ([cx-platform-store#26](https://github.com/cx-home/cx-platform-store/issues/26))
- The native node path now accepts documents with text children, so a fields-shaped put runs within 10% of an attribute-shaped one. ([cx-platform-store#29](https://github.com/cx-home/cx-platform-store/issues/29))
- Fixed: the journal builtin no longer turns every shaped record list argument into records, removing a large allocation cost. ([cx-platform-store#30](https://github.com/cx-home/cx-platform-store/issues/30))
- Reduced device flushes and per-row overhead in the store's set-alias path; a 1M-row load fell from 98.7 s to 93.2 s. ([cx-platform-store#32](https://github.com/cx-home/cx-platform-store/issues/32))
- A columnar commit at durability `none` no longer flushes the device, removing two full syncs per `put-docs` batch. ([cx-platform-store#47](https://github.com/cx-home/cx-platform-store/issues/47))
- The store daemon now stays at about 278 MB resident after loading 1,000,000 documents, down from 12,722 MB. ([cx-platform-store#58](https://github.com/cx-home/cx-platform-store/issues/58))
- A single writer now sustains about 10,800 single-document writes/s into a 1,000,000-document store, up from 51.7/s. ([cx-platform-store#59](https://github.com/cx-home/cx-platform-store/issues/59))
- Four concurrent writers now sustain about 21,600 single-document writes/s into a 1,000,000-document store, up from 97.6/s. ([cx-platform-store#60](https://github.com/cx-home/cx-platform-store/issues/60))
- Point reads by key on a 1,000,000-document store now run at about 13,000 reads/s, up from 608/s. ([cx-platform-store#61](https://github.com/cx-home/cx-platform-store/issues/61))
- A path query with a child predicate over 1,000,000 documents now answers in milliseconds instead of 34.6 s, because range indexes are kept up to date during bulk puts. ([cx-platform-store#62](https://github.com/cx-home/cx-platform-store/issues/62))
- Text phrase queries over 1,000,000 documents now run at or above the best comparison engine's rate, up from 7.4 queries/s. ([cx-platform-store#63](https://github.com/cx-home/cx-platform-store/issues/63))
- Text proximity queries over 1,000,000 documents now run at about 128 queries/s, up from 7.4 queries/s. ([cx-platform-store#64](https://github.com/cx-home/cx-platform-store/issues/64))
- Geo bounding-box queries over 1,000,000 documents now answer in under 1 ms (median) instead of 30.3 s, because range indexes follow every write. ([cx-platform-store#65](https://github.com/cx-home/cx-platform-store/issues/65))
- The store SQL facade now plans equi-joins with keys, so a three-table join over the 420-row sample runs in a few milliseconds instead of minutes. ([cx-platform-store#93](https://github.com/cx-home/cx-platform-store/issues/93))
- A store level encode now uses less memory because the radix sort reuses its buffer instead of allocating a second one on every sort. ([cx-platform-store#96](https://github.com/cx-home/cx-platform-store/issues/96))
- Bulk loading into the store with `put-docs` collects less often, closing the 5 to 9 percent gap between native and interpreted runs. ([cx-platform-store#99](https://github.com/cx-home/cx-platform-store/issues/99))
- Postgres wire catalog statements such as `SELECT 1` and `pg_catalog` queries now answer in about 0.09 s instead of 12 s on a 1,000,000-document store. ([cx-platform-store#101](https://github.com/cx-home/cx-platform-store/issues/101))
- Postgres wire `SELECT *` now stays on the column path, so a 200-row table preview takes about 0.12 s instead of 10 s on a 1,000,000-document store. ([cx-platform-store#102](https://github.com/cx-home/cx-platform-store/issues/102))
- Postgres wire `ORDER BY ... LIMIT n` no longer sorts the whole column, keeping the server near 119 MB instead of 1.65 to 1.96 GB on a 1,000,000-document store. ([cx-platform-store#107](https://github.com/cx-home/cx-platform-store/issues/107))
- Postgres wire: the first statement after a server start no longer waits 12 s to build the summary, and a cold `count(*)` no longer blocks other sessions; `col-warm=true` builds it at start. ([cx-platform-store#108](https://github.com/cx-home/cx-platform-store/issues/108))
- Postgres wire: a single write no longer makes the next catalog statement or `count(*)` revisit every document; they answer in about 0.05 s instead of 11 s. ([cx-platform-store#109](https://github.com/cx-home/cx-platform-store/issues/109))
- An s3 store journal no longer re-uploads the whole refs manifest on every commit, so append rate stays flat as the journal grows. ([cx-platform-store#110](https://github.com/cx-home/cx-platform-store/issues/110))
- Postgres wire `SELECT`, `UPDATE` and `DELETE ... WHERE id = ...` now seek the key and answer in about 0.05 s instead of 9 to 12 s on a 1,000,000-document store. ([cx-platform-store#112](https://github.com/cx-home/cx-platform-store/issues/112))
- Opening a journal on an s3 store no longer fetches every lineage key twice and every object eagerly, cutting the requests made before the first read. ([cx-platform-store#115](https://github.com/cx-home/cx-platform-store/issues/115))
- Postgres wire: a statement naming a column one row lacks, including `SELECT *` of a table with a NULL, now stays on the column path instead of taking about 11 s on 1,000,000 documents. ([cx-platform-store#118](https://github.com/cx-home/cx-platform-store/issues/118))
- Kept column state is now visited once per change instead of twice for table-document puts, deletes and replace, reopen or swap. ([cx-platform-store#127](https://github.com/cx-home/cx-platform-store/issues/127))
- Postgres wire `UPDATE` and `DELETE` with `IN`, `OR`, `NOT`, `IS NULL` or column-against-column WHERE now use the kept-list seek instead of walking every document (7 to 9 s on 1,000,000 documents). ([cx-platform-store#130](https://github.com/cx-home/cx-platform-store/issues/130))
- The encrypted s3 store's cipher is much faster, so opening a store with 10,000 commits no longer takes hundreds of seconds to decrypt its sealed lineage. ([cx-platform-store#135](https://github.com/cx-home/cx-platform-store/issues/135))
- Kept column lists no longer fall off the column engine when one row lacks a column or a new attribute appears, so Postgres wire queries stay fast. ([cx-platform-store#141](https://github.com/cx-home/cx-platform-store/issues/141))
- Fixed: grading the connector's 589-case corpus no longer slows down case by case as it runs; the per-case growth came from the memory runtime and is fixed at the root. ([cx-private#1515](https://github.com/cx-home/cx-private/issues/1515))
- Fixed: the purity checker builds its builtin table once instead of per call; loading connector, flow and sso together dropped from 0.52 s to 0.17 s. ([cx-private#1588](https://github.com/cx-home/cx-private/issues/1588))
- XAP state reads no longer replay the whole journal: reading one document over 10,000 commits dropped from 77.2 ms to 25.2 ms and from 449 MB to 371 MB. ([cx-private#1837](https://github.com/cx-home/cx-private/issues/1837))
- The enterprise workload comparison with Python is closed; on the 12-core JSON echo server cx now does 64,715 req/s against Python's 56,439, with p99 4.5 ms against 30.7 ms. ([cx-private#1869](https://github.com/cx-home/cx-private/issues/1869))
- `fasta` at 25,000,000 now finishes in 17.3 s using 13.6 MB, against Python 3.12's 21.7 s and 19.7 MB, instead of holding 23 GB and dying with SIGBUS. ([cx-private#1886](https://github.com/cx-home/cx-private/issues/1886))
- Fixed a regression: on the HTTP JSON echo server at 128 connections throughput is now +23% (127,361 req/s) and memory 35 MB instead of 119 MB, and template rendering recovered. ([cx-private#1922](https://github.com/cx-home/cx-private/issues/1922))
- Call-path overhead in generated C was cut: the assignment barrier now costs 0% median on template-render, with peak memory the same or lower. ([cx-private#1924](https://github.com/cx-home/cx-private/issues/1924))
- Records with the same shape now share their key list, cutting memory on large CSV, JSON and SQL results; JSON 1 MB peaks at 22.7 MB against Python's 30.7 MB, and is 0.60 s versus 0.71 s. ([cx-private#1925](https://github.com/cx-home/cx-private/issues/1925))
- `cx pivots` adds columnar tables with fused grouping and column kernels; on TPC-H SF1 queries run 0.37x to 0.99x of pandas' time and use 0.04x to 0.23x of its memory. ([cx-private#1957](https://github.com/cx-home/cx-private/issues/1957))
- Loading a standard-library module no longer leaves about 1 MB resident; the json-codec 1 KB benchmark now peaks at 13.5 MB against Python's 13.7 MB and runs in 0.78 s against 1.19 s. ([cx-private#1977](https://github.com/cx-home/cx-private/issues/1977))
- The csv-aggregate benchmark now runs in 0.50 s against Python's 3.35 s and peaks at 13.5 MB against 15.0 MB, after small files are read on one core. ([cx-private#1978](https://github.com/cx-home/cx-private/issues/1978))
- `cx build --native` programs that read a large argument no longer decline on the item cap; k-nucleotide, fasta and the other tested programs now run at or under interpreted time. ([cx-private#2005](https://github.com/cx-home/cx-private/issues/2005))
- `cx build --native` binary-trees no longer copies whole trees into every native call: 727 ms against 828 ms interpreted, with peak memory 133 MB against 152 MB. ([cx-private#2006](https://github.com/cx-home/cx-private/issues/2006))
- `cx build --native` spectral-norm no longer converts its captured vector on every row call: 706 ms against 745 ms interpreted, with peak memory 18 MB against 30 MB. ([cx-private#2007](https://github.com/cx-home/cx-private/issues/2007))
- Fixed: `json:emit` no longer reconverts the whole parsed document on every call in native builds; the 16-33% emit slowdown is gone and peak memory is lower. ([cx-private#2009](https://github.com/cx-home/cx-private/issues/2009))
- HTTP servers handling 10,000 connections use much less peak memory again: the dispatch queue is bounded by default after a +240% rise between two builds. ([cx-private#2012](https://github.com/cx-home/cx-private/issues/2012))
- `cx-columnar` no longer loads Arrow, Parquet, MySQL, curl, libpq and OpenSSL at start-up, removing about 11.5 MB from the peak memory of every run. ([cx-private#2022](https://github.com/cx-home/cx-private/issues/2022))
- A by-value `@[heap]` receiver or parameter is no longer heap-copied on every call, removing 96 bytes of allocation per element accessor on hot paths. ([cx-private#2027](https://github.com/cx-home/cx-private/issues/2027))
- The store now matches RocksDB on write throughput with one writer and is ahead with 16 and 64 writers; its peak memory on the heavy-write test is still 1.32x RocksDB's, tracked in cx-private#2123. ([cx-private#2037](https://github.com/cx-home/cx-private/issues/2037))
- Multi-core rows now compare cx on `[par k]` with Python multiprocessing on csv-aggregate, json-codec, template-render and sql-roundtrips, plus an HTTP scaling ledger up to k = 56. ([cx-private#2040](https://github.com/cx-home/cx-private/issues/2040))
- Native `cx` now matches Go on the ten Benchmarks Game programs within 2% time and 5% memory, including a faster `replace` on subjects over 4 MiB. ([cx-private#2052](https://github.com/cx-home/cx-private/issues/2052))
- Built programs now start below the collector's first goal: the first mark heap is 221,184 bytes, and an `n-body --native` start-up runs no collection. ([cx-private#2068](https://github.com/cx-home/cx-private/issues/2068))
- The collector no longer keeps a partly used span per size class for every idle thread, cutting about 270 KB per idle server thread. ([cx-private#2074](https://github.com/cx-home/cx-private/issues/2074))
- Native fannkuch-redux now matches the Go program of the same algorithm: time ratio 0.96 at size 12 and 0.93 at size 10, with lower peak memory. ([cx-private#2120](https://github.com/cx-home/cx-private/issues/2120))
- Native k-nucleotide at 25M records now runs in 473 ms against 1,076 ms for the equivalent Go program, with the same peak memory. ([cx-private#2121](https://github.com/cx-home/cx-private/issues/2121))
- TLS 1.3 handshakes in the mbedtls backend are faster through new P-256 and X25519 code paths, targeting the roughly 6x CPU gap to OpenSSL. ([v#39](https://github.com/cx-home/v/issues/39))
- Eight native threads no longer starve each other during concurrent collections: the 8-thread store workload now takes 194 ms instead of 630 ms, about 1.7x the 4-thread time instead of 3.7x. ([v#52](https://github.com/cx-home/v/issues/52))
- Fixed: with many cx processes on one machine, the collector no longer wakes a parallel mark pool for marks that were only slow from waiting on a core. ([v#55](https://github.com/cx-home/v/issues/55))
- The collector has a young generation for short-lived objects; csv-aggregate peak memory is 0.76x Python's and json-codec 0.72x on 100 MB and 1 KB inputs. ([v#56](https://github.com/cx-home/v/issues/56))
- With 16 or more threads on one heap, a collection now marks in parallel instead of on one marker, so `[par 16]` and above beat Python on wall time (template-render 0.76 s against 1.01 s at 16). ([v#62](https://github.com/cx-home/v/issues/62))
- Array `push`, `set` and the grow copy no longer run the write barrier for element types that hold no pointers. ([v#63](https://github.com/cx-home/v/issues/63))
- A by-value `@[heap]` receiver or parameter is no longer heap-copied on every call, removing about 96 bytes of allocation per accessor call. ([v#73](https://github.com/cx-home/v/issues/73))
- Built programs no longer run two start-up collection cycles that free nothing, because hot functions are linked from records written at build time. ([v#76](https://github.com/cx-home/v/issues/76))
- Program start-up no longer carves a whole page for each size class the module initializers touch; 64 classes now carve 98 KB instead of 508 KB. ([v#89](https://github.com/cx-home/v/issues/89))
- The collector's adaptive headroom no longer paces `put-docs` into more collections when the writer becomes cheaper, removing the 7 to 10 percent extra CPU time that appeared. ([v#94](https://github.com/cx-home/v/issues/94))
- A large-block churn workload no longer re-faults most of its memory; peak growth fell from about 1,000 MB to 163 MB in the reverse-complement test. ([v#98](https://github.com/cx-home/v/issues/98))
- Sixteen workers making large blocks no longer queue on the collector's pool lock; waiting fell to about 24 percent of thread time, with no decommits under the lock. ([v#100](https://github.com/cx-home/v/issues/100))
- A concurrent collection no longer marks an extra 50 to 65 MB in a single cycle on cx's 10M-row columnar load; 0 such bursts in 6 of 6 runs. ([v#107](https://github.com/cx-home/v/issues/107))
- A span request no longer walks pooled spans of the other kind before carving; a 1M-row bulk load now spends about 1 ms there against 24 to 33 ms before. ([v#108](https://github.com/cx-home/v/issues/108))
- The collector's permanent generation now takes in an object a stack named at promotion; scanning a held loaded array at each full collection fell from about 95 ms to under 0.3 ms. ([v#115](https://github.com/cx-home/v/issues/115))
- No change: the parsed-JSON representation stays as it is, because measurement found no allocation-volume defect to slim. ([cx-core-data#91](https://github.com/cx-home/cx-core-data/issues/91))
- No change: SQLite's own locking accounts for 83% of each SELECT round trip, so no further speedup on the cx side was possible. ([cx-platform-db#8](https://github.com/cx-home/cx-platform-db/issues/8))
- No change: a proposed lever for the store's 1,000,000-document bulk load gained nothing beyond noise (about 32,000 documents/s either way) and was not shipped. ([cx-platform-store#57](https://github.com/cx-home/cx-platform-store/issues/57))
- Fixed: the sum of a comprehension is folded in place again, at no more than 65,536 bytes a pass and one collection. ([cx-core-code#361](https://github.com/cx-home/cx-core-code/issues/361))
- A connector walk of 100,000 records over HTTP now peaks at 36.22 MB, against 37 MB for Python's whole run; it sat at about 67 MB. ([cx-core-code#368](https://github.com/cx-home/cx-core-code/issues/368))
- Fixed: the HTTP client's response read no longer copies the whole buffer on every 8 KB read; a 52.4 MB JSON page is read and parsed in 0.28 s against 0.37 s for Python's urllib, where the read alone took 10.8 s. ([cx-core-code#369](https://github.com/cx-home/cx-core-code/issues/369))
- Fixed: `$map-get` on a JSON-decoded map no longer builds the map's whole entry list on every call; a read costs about 2,200 instructions where it cost about 14,600, whatever the map's width. ([cx-core-code#373](https://github.com/cx-home/cx-core-code/issues/373))
- Fixed: `$map-put` of the value `true` no longer copies the whole map on every put; a fold of such puts now runs within 2x of the same fold with another value. ([cx-core-code#375](https://github.com/cx-home/cx-core-code/issues/375))
- `$cx:canonical` of a six-field record now takes 2.35 µs against 2.32 µs for Python's `json.dumps` with sorted keys; it took 14.2 µs. ([cx-core-code#376](https://github.com/cx-home/cx-core-code/issues/376))
- Loading `cx-platform/connector` by name now holds 3.24 MB above a program that loads only `cx-stdlib/env`; it held 59-67 MB resident. ([cx-core-code#378](https://github.com/cx-home/cx-core-code/issues/378))
- `$cx:select` with a one-name selector now costs about 0.43 µs a call, where it cost 1.62 µs. ([cx-core-code#379](https://github.com/cx-home/cx-core-code/issues/379))
- Fixed: `$http:get` now holds the response body once; a 49.3 MiB page peaks at 58.0 MB against 125.2 MB for Python's urllib, where it held 3.2x the body. ([cx-core-code#380](https://github.com/cx-home/cx-core-code/issues/380))
- A builtin call no longer searches the stdlib modules by name on every call; that search fell from about 9 % of a validation pass to 0.54 %. ([cx-core-code#383](https://github.com/cx-home/cx-core-code/issues/383))
- `$map-get` on a decoded record inside a compiled comprehension now costs about 0.1 µs a call, where it cost 0.44 µs; building a six-field tuple for 100,000 records takes 48.4 ms, where it took 284.9 ms. ([cx-core-code#384](https://github.com/cx-home/cx-core-code/issues/384))
- Fixed: the interpreter's dead-stack scrub no longer runs about once a call in a served connector publish; its share of the evaluating thread fell from 4.07 % to 0.48 %. ([cx-core-code#385](https://github.com/cx-home/cx-core-code/issues/385))
- Fixed: `cx corpus` now empties the compiled caches after each case; a corpus of 714 cases that load a library by path held 4.3 GB live after 14 s. ([cx-core-code#387](https://github.com/cx-home/cx-core-code/issues/387))
- Selecting one path on many documents now parses the path once and can answer a count without building the match set: 349 bytes a call, where it allocated 24,847 bytes. ([cx-core-code#389](https://github.com/cx-home/cx-core-code/issues/389))
- Fixed: a def of a module loaded by name now costs no more than the same source loaded by path; the connector walk read about 10x the instructions a page by name. ([cx-core-code#390](https://github.com/cx-home/cx-core-code/issues/390))
- Fixed: the heads-only load of a library given by path no longer adds 7 % instructions to a connector walk; the walk now reads 0.831 of the instructions it reads with the lazy load off. ([cx-core-code#391](https://github.com/cx-home/cx-core-code/issues/391))
- `$cx:canonical` of an element with a symbol-valued attribute now costs what the same element with a string attribute costs; it cost about 5x. ([cx-core-code#393](https://github.com/cx-home/cx-core-code/issues/393))
- Fixed: on x86-64, a fold of `$map-put` of `true` now runs level with the same fold of another value (0.92x to 1.01x); it read 3.7x to 9.0x. ([cx-core-code#397](https://github.com/cx-home/cx-core-code/issues/397))
- The interpreter's own bookkeeping for one served bus publish (path steps, `?match` and `?let` frames, element building) now allocates 19.4 KB, where it allocated 88.8 KB. ([cx-core-code#399](https://github.com/cx-home/cx-core-code/issues/399))
- Fixed: `[$string <element>]` is no longer quadratic in the child count; 3,200 children now take about 99 µs, where they took 24 ms. ([cx-core-code#408](https://github.com/cx-home/cx-core-code/issues/408))
- The first `$arr-sort` call in a process no longer walks the whole stdlib dispatch chain: it now makes 16 KB of the binary's code resident instead of 864 KB. ([cx-core-code#410](https://github.com/cx-home/cx-core-code/issues/410))
- Fixed: a `$map-put` of a key already in the map no longer copies the map; a fold of 12,000 replacing puts now costs 0.63 G instructions, 0.97x the cost of new keys, where it cost 146.6 G. ([cx-core-code#411](https://github.com/cx-home/cx-core-code/issues/411))
- A `?for` whose yield is an effect call such as `$sql-exec` with computed arguments now stays on the compiled loop: about 45.9 K instructions a record against 51.7 K, and the connector's walk-to-table row reads 0.949x Python. ([cx-core-code#412](https://github.com/cx-home/cx-core-code/issues/412))
- An impure def's body now runs on the compiled tree instead of the tree walker; one connector bus publish costs 0.54 M instructions where it cost 0.74 M. ([cx-core-code#413](https://github.com/cx-home/cx-core-code/issues/413))
- Rendering, hashing and parsing a 12,000-child element now allocate far less: `render_canonical` 1.00x its canonical bytes (was 12x), `cx_node_hash` 0.04x (was 18x) and `cx.parse` 2.75x (was 4.9x). ([cx-core-code#422](https://github.com/cx-home/cx-core-code/issues/422))
- Fixed: the flow saga workload's peak memory is back to 36.2 MB from 41.7 MB after the compiled impure-def work, and its wall time is lower than before. ([cx-core-code#424](https://github.com/cx-home/cx-core-code/issues/424))
- The flow saga workload now generates 19 native units instead of 47 and its tree nodes shrink from 528 B to 240 B; peak memory reads 34.5 MB. ([cx-core-code#425](https://github.com/cx-home/cx-core-code/issues/425))
- Fixed: with native code off, an impure def without `[effects]` is no longer treated as an io forwarder, which had raised the flow saga workload's peak memory from 33.3 MB to 44.5 MB. ([cx-core-code#426](https://github.com/cx-home/cx-core-code/issues/426))
- Fixed: the CSV bulk 200k workload's peak memory is back to 13.3 MB from 15.0 MB. ([cx-core-code#431](https://github.com/cx-home/cx-core-code/issues/431))
- Fixed: `diagram:code-diagram` over a data document no longer grows 2.3x to 3.4x in steps for each doubling of a record's fields. ([cx-core-code#435](https://github.com/cx-home/cx-core-code/issues/435))
- Fixed: `diagram:of-source` in the mermaid format no longer grows its bytes quadratically with the number of top-level forms in a flowchart. ([cx-core-code#436](https://github.com/cx-home/cx-core-code/issues/436))
- A body inside `$perf:count` now takes the same compiled path it takes in a program: a tail-recursive def inside a count runs 37 collections, the same as without the count. ([cx-core-code#438](https://github.com/cx-home/cx-core-code/issues/438))
- A bundled module's def bodies are no longer rebuilt at run time: loading the connector, opening it and making the first call retire 302 M instructions where they retired 832 M. ([cx-core-code#439](https://github.com/cx-home/cx-core-code/issues/439))
- Fixed: the `$perf:count` budget row `stdlib/perf.cx:count` no longer reads 207,936 bytes against its recorded 30,640 with native code on. ([cx-core-code#442](https://github.com/cx-home/cx-core-code/issues/442))
- A call to an impure platform builtin now costs about what a pure one does: `session-token-get` reads 2.4 K instructions a call where it read 11.9 K. ([cx-core-code#443](https://github.com/cx-home/cx-core-code/issues/443))
- A string `[=]` test in a compiled run now costs about 310 instructions where it cost 866. ([cx-core-code#449](https://github.com/cx-home/cx-core-code/issues/449))
- Two more impure platform builtins now cost under 3 K instructions a call: `session-token-put` reads 2.5 K (was 4.5 K) and `audit-binding` 1.3 K (was 6.6 K). ([cx-core-code#451](https://github.com/cx-home/cx-core-code/issues/451))
- Fixed: 14 unclosed connector environments in one process no longer hold 11.1 MB after they finish; the collector now frees them and 0 B is kept. ([cx-core-code#453](https://github.com/cx-home/cx-core-code/issues/453))
- A bundled module's built def bodies and consts are no longer marked again as young objects in every collection while the module is first used. ([cx-core-code#454](https://github.com/cx-home/cx-core-code/issues/454))
- Interpreted cx now builds small records faster: a raw database write of 100,000 rows reads 1.03x Python on wall time where it read 1.59x. ([cx-core-code#455](https://github.com/cx-home/cx-core-code/issues/455))
- A program that opens a journal, binds an audit and opens a connector now makes about 0.9 MB more of the binary's text resident than the same write with no connector, where it made 5.6 MB. ([cx-core-code#456](https://github.com/cx-home/cx-core-code/issues/456))
- Fixed: the walker's join no longer builds a row's entry array at every key comparison; `fused_join_records_keep_test` runs in about 40 s where it took 23 to 45 minutes. ([cx-core-code#459](https://github.com/cx-home/cx-core-code/issues/459))
- A 12,000-member string-keyed map with scalar values now peaks at about 124 B a member where it cost about 240 B. ([cx-core-code#461](https://github.com/cx-home/cx-core-code/issues/461))
- Fixed: `[group-by]` on a decimal key no longer scans every group for each row, which had made 8,000 distinct keys take 5.5 s against 0.01 s for an int key. ([cx-core-code#463](https://github.com/cx-home/cx-core-code/issues/463))
- Fixed: two profile-guided builds of the same source no longer differ by 18 % on JSON conversion; five builds are now 1.11 % apart. ([cx-core-code#464](https://github.com/cx-home/cx-core-code/issues/464))
- A call of a def with `[effects]` no longer rebuilds the capability set every time: 1,000 calls allocate 0 B where they allocated 1.3 MB. ([cx-core-code#465](https://github.com/cx-home/cx-core-code/issues/465))
- Fixed: the JSON codec program's peak memory no longer takes one of two values by build; five profile-guided builds of the same code are now 0.8 MB apart and at most 19.7 MB. ([cx-core-code#466](https://github.com/cx-home/cx-core-code/issues/466))
- Fixed: a `[?reduce]` that grows a set with `set:add` is now linear instead of quadratic; a fold of 1,000,000 adds takes 0.23 s against 0.17 s for the same fold with `$map-put`. ([cx-core-code#468](https://github.com/cx-home/cx-core-code/issues/468))
- Fixed: a `[?def]` called once a page no longer keeps the whole previous page live through leftover words in the evaluator's re-entered frames; peak memory at 768 pages drops from 25.00 MB to 23.05 MB. ([cx-core-code#469](https://github.com/cx-home/cx-core-code/issues/469))
- Building a ten-attribute record with a formatted clock now takes 0.481 µs a turn instead of 2.6 µs, and the clock expression alone 0.354 µs instead of 1.3 µs. ([cx-core-code#471](https://github.com/cx-home/cx-core-code/issues/471))
- A bundled module def now enters its common case as a native: the store's `audit:emit` costs no more than the direct call of the native it starts with, where it cost about 1.1 µs a record more. ([cx-core-code#474](https://github.com/cx-home/cx-core-code/issues/474))
- Fixed: an element with an atom-typed attribute such as `[delta op=:create …]` now takes the store's fast put path instead of rendering, parsing and hashing its text; 12,000 journal appends take 345 ms against 338 ms for the string form, where they took 616 ms. ([cx-core-data#101](https://github.com/cx-home/cx-core-data/issues/101))
- `new_attribute` no longer copies its 112 B meta parameter to the heap on every call; building a three-attribute record allocates 176 B instead of 512 B. ([cx-core-data#103](https://github.com/cx-home/cx-core-data/issues/103))
- Parsing one 85-byte event now allocates 869 B instead of 3,579 B, and a journal read on a `file://` store allocates about 2,100 B an entry instead of 6,845 B. ([cx-core-data#104](https://github.com/cx-home/cx-core-data/issues/104))
- A `kind=http` walk of a cursor-paged API into a table, which took 5.81x Python's time and 1.85x its peak memory at 100,000 records, was reworked in the kit's record loop. One walk reaches at most 10,000 pages, so 2,000,000 records at 200 a page. ([cx-platform-connector#58](https://github.com/cx-home/cx-platform-connector/issues/58))
- A connector's start (open a `kind=http` gateway and make one call) now peaks at 28.2 MB, 0.87x Python with requests, where it peaked at 39.5 MB. ([cx-platform-connector#60](https://github.com/cx-home/cx-platform-connector/issues/60))
- A `kind=db` write verb now takes a page of rows in one transaction: a write costs 2.009 µs a record and 20.12 MB peak at 100,000 records, where one call a record took 416x Python's time. ([cx-platform-connector#61](https://github.com/cx-home/cx-platform-connector/issues/61))
- `connector:run` no longer reads a spend-ledger window that grows with every call: a served 1 KB publish costs 0.820 ms at 10,000 calls against 0.838 ms at 500, and is 4.8x faster at 2,000 calls. ([cx-platform-connector#62](https://github.com/cx-home/cx-platform-connector/issues/62))
- A first `sync:run` of 12,000 records now takes 0.37 s and 30.7 MB against Python's 0.86 s and 34.9 MB, where it took 85 s appending one durable journal entry per delta. ([cx-platform-connector#75](https://github.com/cx-home/cx-platform-connector/issues/75))
- A served `kind=bus` publish of 1 KB no longer allocates about 555 KB on the evaluating thread. ([cx-platform-connector#88](https://github.com/cx-home/cx-platform-connector/issues/88))
- Building a connector package skeleton from a GraphQL schema is now linear in the number of types (1.97x the steps for 2x the schema), where it grew about 3x a doubling. ([cx-platform-connector#91](https://github.com/cx-home/cx-platform-connector/issues/91))
- Fixed: a bus publish's own allocation is back to 1.00 B a payload byte (from 1.87) and the sync index memory row reads 4.50x under its 5.3x bar. ([cx-platform-connector#92](https://github.com/cx-home/cx-platform-connector/issues/92))
- The sync index writes a segment's entries as one value: its puts now cost 0.173 MB of a 12,000-record `sync:run` peak, where they cost 0.85 MB. The old segment form still reads. ([cx-platform-connector#97](https://github.com/cx-home/cx-platform-connector/issues/97))
- New `[$sql-exec-many]` binds and runs many rows in one call; writing 100,000 rows to SQLite takes 131.9 ms against 132.8 ms for Python's `executemany`, on 8.72 MB against 9.65 MB. ([cx-platform-db#18](https://github.com/cx-home/cx-platform-db/issues/18))
- New `[$sql-exec-page]` writes a page of named rows in one native transaction; a connector's kept database call now costs 0.083 M instructions and 1.43 KB over the raw loop. ([cx-platform-db#20](https://github.com/cx-home/cx-platform-db/issues/20))
- One served `fabric:publish` of 1 KB now allocates 7,973 bytes on the client, down from 24,584; the request frame is built in one block and each handle reuses one read block. ([cx-platform-fabric#23](https://github.com/cx-home/cx-platform-fabric/issues/23))
- A served `fabric:publish` from a held link is faster: the client spins briefly for the reply and the daemon reads the clock in UTC. The issue also records where the remaining time goes, part by part. ([cx-platform-fabric#32](https://github.com/cx-home/cx-platform-fabric/issues/32))
- A served fabric no longer parses and renders each event's text on every hop: 1,000 publishes of 1 KB take 34.2 ms against a 43.0 ms bar, and draining 1,000 rows takes 10.3 ms against an 11.0 ms bar. ([cx-platform-fabric#33](https://github.com/cx-home/cx-platform-fabric/issues/33))
- Fixed: a received fabric event that is not spliced is no longer rendered an extra time to fill `bytes=`; a walk of 50 messages of 4 MB takes 11.10 ms a message against 13.27 ms before. ([cx-platform-fabric#36](https://github.com/cx-home/cx-platform-fabric/issues/36))
- Fixed: the http client reads a 52.4 MB response body and parses it in 0.28 s against 0.37 s for Python's urllib and `json.loads`, on 237.7 MB against 399.0 MB; the read alone took 10.5 s. ([cx-platform-net#33](https://github.com/cx-home/cx-platform-net/issues/33))
- `$audit:emit` of one connector record into a `mem://` journal now takes about 31 µs instead of about 260 µs, and stays flat over 10,000 records. ([cx-platform-store#150](https://github.com/cx-home/cx-platform-store/issues/150))
- `$journal:append` of small records now runs ahead of Python on time and memory for one row and level on time, ahead on memory, for the other; the journal keeps appended records in sealed runs by default. ([cx-platform-store#151](https://github.com/cx-home/cx-platform-store/issues/151))
- A closed `file://` journal now holds about 44 B on disk a small record, 0.81x what SQLite writes for the same 12,000 rows, where it wrote about 2.8 KB a record. ([cx-platform-store#154](https://github.com/cx-home/cx-platform-store/issues/154))
- Fixed: a process appending to a `file://` journal no longer grows about 1.6 KB an append without bound; it now holds under 1 B a record over the last two doublings to 6,144,000 appends. ([cx-platform-store#158](https://github.com/cx-home/cx-platform-store/issues/158))
- `$audit:query` over a `mem://` journal no longer allocates far more than the records it reads; eleven queries over 500 records grow the process by 2.08 MB against 2.1 MB for Python. ([cx-platform-store#161](https://github.com/cx-home/cx-platform-store/issues/161))
- Fixed: on x86-64 an encrypted s3 journal of 10,000 commits now opens in 1.40x to 1.43x the time of the same store unencrypted, where it took 2.05x to 2.23x; the V fork's SHA-256 uses the processor's SHA instructions. ([cx-platform-store#167](https://github.com/cx-home/cx-platform-store/issues/167))
- Fixed: opening an s3 journal for write after 10,000 commits no longer takes 123 s; the open that folds the lineage now takes at most twice the read-only open. ([cx-platform-store#168](https://github.com/cx-home/cx-platform-store/issues/168))
- One audit append now allocates about 8 KB on a `mem://` journal and about 11 KB on a `file://` one, where it allocated 61 to 68 KB a record. ([cx-platform-store#170](https://github.com/cx-home/cx-platform-store/issues/170))
- The store serving four SQL statements through its Postgres listener now peaks at 59.6 to 61.9 MB against 94.6 to 149.6 MB for PostgreSQL 18.7 on the same machine, where it peaked at 216 to 234 MB. ([cx-platform-store#171](https://github.com/cx-home/cx-platform-store/issues/171))
- Fixed: reopening a `file://` journal store no longer decodes a whole sealed run once for each log record the seal holds, which cost 11 to 15 GB of allocation and about 12 s at `$journal:open`. ([cx-platform-store#172](https://github.com/cx-home/cx-platform-store/issues/172))
- `store:put-doc` of a 12,000-entry `[index]` element now allocates 6.74 MB, 3.6x its canonical text, instead of 37.7 MB. ([cx-platform-store#174](https://github.com/cx-home/cx-platform-store/issues/174))
- Fixed: the first `delete-doc` of an absent address in a process no longer scans the whole journal; at 192,000 records it takes 4.32 ms and allocates 0.5 MB, where it took 913 ms and 294 MB. ([cx-platform-store#180](https://github.com/cx-home/cx-platform-store/issues/180))
- Fixed: a delete on a group-served store no longer rewrites and searches the whole deleted list; after 64,000 deletes the next one takes 3.42 ms and allocates 2,090 B, where it took 81 ms and 24.6 MB. ([cx-platform-store#185](https://github.com/cx-home/cx-platform-store/issues/185))
- A deployment host's connector audit records now go to their own journal with a group flush by default, so they no longer pay the acts journal's full flush for each record; a served publish through the host costs 0.979x the connector alone. ([cx-platform-xap#39](https://github.com/cx-home/cx-platform-xap/issues/39))
- The report card has a xap-serving row: the storefront page served over HTTP at 176,442 requests a second against 25,736 for Go `net/http` with `html/template`, p99 1.2 ms against 11.7 ms, on less memory. ([cx-private#2128](https://github.com/cx-home/cx-private/issues/2128))
- A `$tail` walk and a splice-first build no longer copy the list at each step: doubling the input now costs 1.93 to 2.10 times the instructions and twice the bytes, and a scanner for list walks that copy is a merge check. ([cx-private#2167](https://github.com/cx-home/cx-private/issues/2167))
- A test now holds that every kind of value is hashed and made canonical from its tree, not rendered to text and parsed back, and each of the 17 places in cx code that did so is rewritten or carries its reason. ([cx-private#2169](https://github.com/cx-home/cx-private/issues/2169))
- The places in cx code that made one call a character or byte now use a native scan verb; the one that remains carries a measured reason, and the scanner for that pattern is a merge check. ([cx-private#2170](https://github.com/cx-home/cx-private/issues/2170))
- No change: one 50 MB page through `connector:run` now reads 0.87x Python's time and 0.645x its peak memory; the kit's remaining time over the raw http read is the core's module load, carried to cx-core-code#378. ([cx-platform-connector#65](https://github.com/cx-home/cx-platform-connector/issues/65))
- No change: each of the 20 remaining places where cx code calls a durable, SQL or network verb inside a loop now carries its stated reason, and the scanner for that pattern is a merge check. ([cx-private#2168](https://github.com/cx-home/cx-private/issues/2168))

#### Store

- `ORDER BY ... LIMIT N` through the store's SQL facade now keeps only the top N rows and stops early instead of building and sorting all rows. ([cx-core-code#327](https://github.com/cx-home/cx-core-code/issues/327))
- Fixed: a query with an absent-tolerant member read over a kept list with one row lacking the column now runs at the speed of the all-rows case, not 25x slower. ([cx-core-code#334](https://github.com/cx-home/cx-core-code/issues/334))
- The store's Phase 3 is complete: consensus, multi-region operation, elastic partitioning, online operations and point-in-time recovery. ([cx-platform-store#18](https://github.com/cx-home/cx-platform-store/issues/18))
- Fixed: a ref advanced more than once is now kept when the store is reopened. ([cx-platform-store#20](https://github.com/cx-home/cx-platform-store/issues/20))
- Fixed: a document or alias removed and re-added within one flush now takes its new place after reopen. ([cx-platform-store#21](https://github.com/cx-home/cx-platform-store/issues/21))
- Fixed: the columnar snapshot rewrite no longer fails with CXER1116 past about 2 million documents; a 3-million-document load now completes. ([cx-platform-store#23](https://github.com/cx-home/cx-platform-store/issues/23))
- Fixed: a batch rotated out by a background seal is no longer acknowledged before it is flushed. ([cx-platform-store#24](https://github.com/cx-home/cx-platform-store/issues/24))
- Fixed: the store-advert head set no longer grows by one stream per journal entry, which was signed and sent at every attach. ([cx-platform-store#27](https://github.com/cx-home/cx-platform-store/issues/27))
- Fixed: the replication group's request-id table is now a bounded window instead of growing by one alias per append. ([cx-platform-store#28](https://github.com/cx-home/cx-platform-store/issues/28))
- Fixed: the columnar store's delta log is now kept open and honors durability `full`, saving 22-32% of a single writer's CPU. ([cx-platform-store#31](https://github.com/cx-home/cx-platform-store/issues/31))
- Fixed: a cxpack store killed during its first log seal now reopens with its data instead of empty. ([cx-platform-store#33](https://github.com/cx-home/cx-platform-store/issues/33))
- Fixed: `put-doc` now stores a shaped record list of 65,536 rows or more correctly, and `get-doc` no longer refuses it with CXER1120. ([cx-platform-store#35](https://github.com/cx-home/cx-platform-store/issues/35))
- Fixed: `get-doc` now returns a document holding a list that is `=` to the document that was put. ([cx-platform-store#36](https://github.com/cx-home/cx-platform-store/issues/36))
- Store path queries now answer as the in-memory evaluator does, so child and position predicates give the same rows on every handle, or refuse. ([cx-platform-store#38](https://github.com/cx-home/cx-platform-store/issues/38))
- The store has a persisted full-text index, kept up to date on put and delete, supporting every query form with BM25 and snippets, locally and remotely. ([cx-platform-store#39](https://github.com/cx-home/cx-platform-store/issues/39))
- The store has a spatial index for bounding box, point-in-polygon and radius queries, answering at or under PostGIS speed on 1,000,000 points. ([cx-platform-store#40](https://github.com/cx-home/cx-platform-store/issues/40))
- The store now has a triple query form with index-backed pattern matching, multi-hop traversal and path queries. ([cx-platform-store#41](https://github.com/cx-home/cx-platform-store/issues/41))
- The range index now serves comprehension and SQL `where` clauses, and `explain-query` reports the rewrite. ([cx-platform-store#42](https://github.com/cx-home/cx-platform-store/issues/42))
- Queries now use secondary indexes through a planner wired into the query path, with a speed check on the plan. ([cx-platform-store#43](https://github.com/cx-home/cx-platform-store/issues/43))
- New `[$store:facets]` counts a field's values by value or by range from the text and range indexes, equal to a grouping query. ([cx-platform-store#44](https://github.com/cx-home/cx-platform-store/issues/44))
- A store opened with `{placement: true}` now plans path, text and range queries by scatter and gather across replication groups. ([cx-platform-store#45](https://github.com/cx-home/cx-platform-store/issues/45))
- Fixed: a linearizable read across a leaseholder kill no longer sometimes fails the linearizability check after a clock step. ([cx-platform-store#46](https://github.com/cx-home/cx-platform-store/issues/46))
- Fixed: a store query returning more results than the connection's outbound queue holds no longer closes the XSP connection. ([cx-platform-store#53](https://github.com/cx-home/cx-platform-store/issues/53))
- Fixed: a voter that catches up through a snapshot past the group-version record now records the group's version. ([cx-platform-store#54](https://github.com/cx-home/cx-platform-store/issues/54))
- Fixed: the XSP daemon no longer closes sessions it is still serving during long operations. ([cx-platform-store#55](https://github.com/cx-home/cx-platform-store/issues/55))
- Fixed: `facets` on a child-text spec now gives the same counts from the index and from a scan. ([cx-platform-store#66](https://github.com/cx-home/cx-platform-store/issues/66))
- Fixed: moving ownership of a large group no longer times out the tenant attach, because the store's operation lock now hands off to waiting requests. ([cx-platform-store#67](https://github.com/cx-home/cx-platform-store/issues/67))
- Fixed: geo distance and area results are now identical on Linux and macOS. ([cx-platform-store#68](https://github.com/cx-home/cx-platform-store/issues/68))
- Fixed: moving ownership of a 100,000-entry group no longer stalls appends for several seconds. ([cx-platform-store#69](https://github.com/cx-home/cx-platform-store/issues/69))
- Fixed: a single-voter group now takes its lease on Linux, where the group clock counted from boot. ([cx-platform-store#71](https://github.com/cx-home/cx-platform-store/issues/71))
- Fixed: a store daemon restarted after its leaseholder was killed now reopens its own store instead of refusing an inline alias record. ([cx-platform-store#73](https://github.com/cx-home/cx-platform-store/issues/73))
- Fixed: a store daemon's config reload no longer returns the new generation's advert as the reload's reply. ([cx-platform-store#79](https://github.com/cx-home/cx-platform-store/issues/79))
- Fixed: the store operator's upgrade no longer drops the StatefulSet's command, args and mounts, so the restarted pod no longer crash-loops. ([cx-platform-store#85](https://github.com/cx-home/cx-platform-store/issues/85))
- Fixed: a rolling upgrade of a store on Kubernetes no longer loses acknowledged appends. ([cx-platform-store#86](https://github.com/cx-home/cx-platform-store/issues/86))
- Fixed: a store daemon's resident memory no longer grows with every append, because closing a journal now releases its cached entries. ([cx-platform-store#87](https://github.com/cx-home/cx-platform-store/issues/87))
- Fixed: a store daemon that serves reads no longer keeps live heap for every entry read and now returns memory after a read burst. ([cx-platform-store#88](https://github.com/cx-home/cx-platform-store/issues/88))
- Fixed: audit verify and query over a closed journal now answer with the journal's own code CXER4612 instead of CXER6202. ([cx-platform-store#89](https://github.com/cx-home/cx-platform-store/issues/89))
- Fixed: TLS store daemons no longer crash under a steady writer when a connection's reader and writer threads resized the same TLS buffers. ([cx-platform-store#90](https://github.com/cx-home/cx-platform-store/issues/90))
- Fixed: `journal:slice` and `journal:since` now end with the fault when an entry's store read fails, instead of silently returning a short page. ([cx-platform-store#91](https://github.com/cx-home/cx-platform-store/issues/91))
- DBeaver and psql can now browse a cx store over the Postgres listener, and a sample store (`examples/cxstore/pgwire-sample`) is provided to try it. ([cx-platform-store#92](https://github.com/cx-home/cx-platform-store/issues/92))
- The store SQL facade builds, stores and maintains nothing by default; indexes and caches are now per-store options. ([cx-platform-store#94](https://github.com/cx-home/cx-platform-store/issues/94))
- Fixed: SQL `sum(col)` no longer wraps past the integer range. ([cx-platform-store#98](https://github.com/cx-home/cx-platform-store/issues/98))
- Fixed: a long Postgres wire read no longer holds the mount's operation lock, so other sessions answer in about 0.2 s while it runs. ([cx-platform-store#103](https://github.com/cx-home/cx-platform-store/issues/103))
- Fixed: Postgres wire SCRAM login over SSL now works for clients that support channel binding, such as psql defaults. ([cx-platform-store#104](https://github.com/cx-home/cx-platform-store/issues/104))
- The Postgres wire listener now offers SCRAM-SHA-256-PLUS (channel binding) on SSL sessions, as PostgreSQL does. ([cx-platform-store#105](https://github.com/cx-home/cx-platform-store/issues/105))
- Fixed: the kept catalog summary and column lists no longer keep old values after a refs-set overwrites a document key's root. ([cx-platform-store#111](https://github.com/cx-home/cx-platform-store/issues/111))
- Fixed: with `CX_STRICT_FALLBACK=1` on `store-serve`, a Postgres wire statement that falls back now answers instead of waiting forever. ([cx-platform-store#113](https://github.com/cx-home/cx-platform-store/issues/113))
- Fixed: a failed http fetch by the remote subtree reader now reports a transport failure instead of reading as a 404 and opening a shorter log. ([cx-platform-store#114](https://github.com/cx-home/cx-platform-store/issues/114))
- Fixed: a failed lazy object fetch after a good open now reports a transport error instead of CXER1120 corruption. ([cx-platform-store#116](https://github.com/cx-home/cx-platform-store/issues/116))
- Fixed: the stored text index, range indexes and name index no longer keep the old document after a refs-set replaces a live key's root. ([cx-platform-store#117](https://github.com/cx-home/cx-platform-store/issues/117))
- Fixed: a failed lineage read on a writable s3 open now fails the open with CXER1101 or CXER1131 instead of writing a fresh lineage generation. ([cx-platform-store#119](https://github.com/cx-home/cx-platform-store/issues/119))
- Fixed: `store-verify`, `store-iter-docs` and http `store-exists` now report a failed fetch as CXER1101 or CXER1131 instead of corruption or absence. ([cx-platform-store#120](https://github.com/cx-home/cx-platform-store/issues/120))
- Fixed: an ftp store reader now fails with CXER1101 when the data connection resets mid-body, and a refused SIZE no longer reads as absent. ([cx-platform-store#121](https://github.com/cx-home/cx-platform-store/issues/121))
- Fixed: the sftp reader (`-d cx_sftp`) now reports a mid-file read error, a failed open and a readdir error instead of treating them as end of file or absence. ([cx-platform-store#122](https://github.com/cx-home/cx-platform-store/issues/122))
- Fixed: an encrypted s3 store now seals alias and ref names in its lineage objects instead of storing them in plaintext. ([cx-platform-store#123](https://github.com/cx-home/cx-platform-store/issues/123))
- Fixed: an ftps data connection closed without close_notify mid-body now fails the read instead of reading as end of data. ([cx-platform-store#124](https://github.com/cx-home/cx-platform-store/issues/124))
- Fixed: verbs that fetch objects now report a failed fetch as a transport error rather than CXER1120 corruption. ([cx-platform-store#125](https://github.com/cx-home/cx-platform-store/issues/125))
- Fixed: a table document's column file no longer keeps the old document after a refs-set replaces its key's root or after a read view swap. ([cx-platform-store#126](https://github.com/cx-home/cx-platform-store/issues/126))
- Fixed: `gc`, `prune` and replication send no longer work from a short live set when an object cannot be fetched; the failure is now reported. ([cx-platform-store#128](https://github.com/cx-home/cx-platform-store/issues/128))
- Fixed: on an encrypted s3 store a failed HEAD no longer turns a later real corruption into CXER1101. ([cx-platform-store#129](https://github.com/cx-home/cx-platform-store/issues/129))
- Fixed: sftp key authentication now works against OpenSSH for every key type, so `sftp://` stores open. ([cx-platform-store#131](https://github.com/cx-home/cx-platform-store/issues/131))
- Fixed: an object-wire client no longer reads a 200 with a non-wire body as present or absent, and a push that uploads nothing no longer reports success. ([cx-platform-store#132](https://github.com/cx-home/cx-platform-store/issues/132))
- Fixed: the catalog summary after deleting a row that carries a column's first value no longer keeps the deleted value or the old column order. ([cx-platform-store#133](https://github.com/cx-home/cx-platform-store/issues/133))
- Fixed: on Linux an ftps control connection reset no longer kills the cx process with SIGPIPE. ([cx-platform-store#134](https://github.com/cx-home/cx-platform-store/issues/134))
- Fixed: an encrypted s3 store's key rotation now re-wraps the sealed lineage, so it no longer reseeds under a new epoch after the old key is destroyed. ([cx-platform-store#136](https://github.com/cx-home/cx-platform-store/issues/136))
- The sftp store reader (`-d cx_sftp`) now has a build and test recipe, and the shipped binary opens `sftp://` stores. ([cx-platform-store#137](https://github.com/cx-home/cx-platform-store/issues/137))
- Fixed: on Linux, an s3 store opened after the endpoint changes in a process now sends its requests to the new endpoint. ([cx-platform-store#138](https://github.com/cx-home/cx-platform-store/issues/138))
- Removed the store's local SIGPIPE workaround for ftps now that the V compiler fork carries the MSG_NOSIGNAL fix; ftps reads still pass on Linux and macOS. ([cx-platform-store#140](https://github.com/cx-home/cx-platform-store/issues/140))
- Fixed: the store's sqlite backend no longer ignores failed writes; a refused object insert, keyed insert, manifest clear or schema creation now answers CXER1116. ([cx-private#1505](https://github.com/cx-home/cx-private/issues/1505))
- Labeled visibility now works through the service tier: principals bind to a class, replication is class-scoped, hash links are checked in-class, and a lower-class journal write is refused. ([cx-private#1939](https://github.com/cx-home/cx-private/issues/1939))
- Fixed: moving store ownership at 100,000 rows no longer stalls writers for seconds; all 10 test moves stayed under 1,000 ms. ([cx-private#2029](https://github.com/cx-home/cx-private/issues/2029))
- Store ownership moves keep every write stall under 1,000 ms with nothing lost: 79 ms at 1,000 entries, 211 ms at 100,000 and 950 ms at 10 million. ([cx-private#2033](https://github.com/cx-home/cx-private/issues/2033))
- Store replication groups replace a killed leaseholder in under 1 second, and every acknowledged append survives a crash. ([cx-private#2034](https://github.com/cx-home/cx-private/issues/2034))
- Store placement now replays to the same slot map, overrides and substrates byte for byte, and a shred reaches every substrate within 24 hours. ([cx-private#2035](https://github.com/cx-home/cx-private/issues/2035))
- A rolling upgrade of a three-node store under load now fails no write, and the operator scenarios pass on a kind cluster. ([cx-private#2036](https://github.com/cx-home/cx-private/issues/2036))
- Fixed: compacting a sealed store lineage no longer un-seals it, so later opens no longer hold the whole chain in memory. ([cx-private#2059](https://github.com/cx-home/cx-private/issues/2059))
- Fixed: an append is no longer refused during a 10 million row preload; the run finished with zero refused or lost appends. ([cx-private#2060](https://github.com/cx-home/cx-private/issues/2060))
- Fixed: a group read that no voter serves now reports the last transport fault, such as `E_NET_FORBIDDEN_ADDRESS`, instead of hiding it. ([cx-private#2061](https://github.com/cx-home/cx-private/issues/2061))
- Fixed: a store node over TLS can now record its own certificate rotation instead of dialing itself in cleartext. ([cx-private#2067](https://github.com/cx-home/cx-private/issues/2067))
- Fixed: a TLS store daemon no longer crashes with signal 11 when a connection is closed under its reader. ([cx-private#2069](https://github.com/cx-home/cx-private/issues/2069))
- Fixed: the store's liveness sweeper no longer closes a peer whose frame arrived while its reader waited for the daemon's lock. ([cx-private#2070](https://github.com/cx-home/cx-private/issues/2070))
- Fixed: a store voter installing a large image now batches entries, so a 10 million entry install finishes and the voter stays heard by its group. ([cx-private#2073](https://github.com/cx-home/cx-private/issues/2073))
- Fixed: a store group leaseholder's append-answering threads no longer park forever; after 13 hourly samples at 10 million rows none were stuck. ([cx-private#2078](https://github.com/cx-home/cx-private/issues/2078))
- Fixed: `$journal:streams` now answers one order whatever was read before: `:default` first, then the named streams by name. ([cx-platform-store#147](https://github.com/cx-home/cx-platform-store/issues/147))
- Fixed: `journal-rotate {streams: "all"}` now writes the segment index rows in the same order whether or not the streams were read before. ([cx-platform-store#148](https://github.com/cx-home/cx-platform-store/issues/148))
- Fixed: `journal-head` on a journal over replication groups is now a group read, so a handle no longer reads a head below its own acknowledged append. ([cx-platform-store#149](https://github.com/cx-home/cx-platform-store/issues/149))
- Fixed: closing a replicated journal now releases its sessions to the voters instead of leaving two descriptors open for each open and close. ([cx-platform-store#152](https://github.com/cx-home/cx-platform-store/issues/152))
- Fixed: `audit:emit` now accepts an `at` with a numeric offset (`±HH:MM`), as the audit spec admits, instead of refusing everything but `Z` with CXER6200. ([cx-platform-store#164](https://github.com/cx-home/cx-platform-store/issues/164))
- Fixed: `$audit:query` with a `streams:` option naming two or more streams now reads them all instead of answering CXER0100. ([cx-platform-store#165](https://github.com/cx-home/cx-platform-store/issues/165))
- Fixed: the store's journal run files now carry `@[has_globals]`, so the store module compiles without `-enable-globals`. ([cx-platform-store#169](https://github.com/cx-home/cx-platform-store/issues/169))
- Fixed: a refusal raised inside a command's body is again recorded on the flow as `:failed`, not `:done`, when the journal keeps its records in runs (the default). ([cx-platform-store#173](https://github.com/cx-home/cx-platform-store/issues/173))
- `$journal:append-all` now works on a store mounted over the wire instead of refusing CXER4610, so a connector sync into a served store sends one request a page; 2,400 records take 0.74 s against 0.82 s for Python, where they took 50 s. ([cx-platform-store#175](https://github.com/cx-home/cx-platform-store/issues/175))
- Fixed: `verify` again reports a tampered chain when the journal keeps its records in runs (the default); nine journal and audit conformance cases that answered valid now pass. ([cx-platform-store#176](https://github.com/cx-home/cx-platform-store/issues/176))
- Fixed: a damaged record inside the active log, with a whole record after it, now makes the open refuse and name the log and the offset, instead of silently dropping every committed entry after it. ([cx-platform-store#177](https://github.com/cx-home/cx-platform-store/issues/177))
- Fixed: `delete-doc` on a store served by a replication group now erases the payload on every voter, not only on the serving node. ([cx-platform-store#179](https://github.com/cx-home/cx-platform-store/issues/179))
- Fixed: a payload appended again after `delete-doc` of its address now reads back in both storage modes of a journal, and everything written before the delete stays erased. ([cx-platform-store#181](https://github.com/cx-home/cx-platform-store/issues/181))
- Fixed: the wire's erase and deletes through SQL or a profile on a mount served by a replication group now remove the payload on every voter, not only on the serving node. ([cx-platform-store#182](https://github.com/cx-home/cx-platform-store/issues/182))
- Fixed: 28 `store-`, `journal-` and `ft-` builtins called with too few arguments now answer CXER0100 naming the builtin instead of ending the process with a panic. ([cx-platform-store#183](https://github.com/cx-home/cx-platform-store/issues/183))
- Fixed: a voter's erase that fails half way no longer leaves the address unerased there when the entry is applied again; a put or an append of the same content after an erase on a group is accepted and lives. ([cx-platform-store#184](https://github.com/cx-home/cx-platform-store/issues/184))
- A background seal no longer copies the store's whole erased set: with 64,000 erased addresses in the store it costs 0.94x the time and 1.00x the bytes of the same seal with 1,000, where it cost 8.56x and 46.10x. ([cx-platform-store#186](https://github.com/cx-home/cx-platform-store/issues/186))
- Fixed: a served store's journal that holds entries written with `lane: 'run'` no longer reads as empty over the wire, and a client's append no longer writes a second seq 1; each such call is now refused with CXER5029 until the served journal reads those entries. ([cx-platform-store#188](https://github.com/cx-home/cx-platform-store/issues/188))
- A read of one entry from a `file://` journal written with `lane: 'run'` no longer copies the entry's blob on the way; the rest of the 6,890 B an entry is the data parser's fixed cost, tracked in cx-core-data#104. ([cx-platform-store#189](https://github.com/cx-home/cx-platform-store/issues/189))
- A first append to a journal stream now takes the store's write lock at most twice, where it took it three times. ([cx-platform-store#190](https://github.com/cx-home/cx-platform-store/issues/190))
- Fixed: a background seal that had been let go kept its block of memory, so the live set could read 742 B for each aggregate touched; the growth now reads 9.5 to 14.0 B against a cap of 64. ([cx-platform-store#191](https://github.com/cx-home/cx-platform-store/issues/191))
- Fixed: `cx store-serve` no longer closes a session it is still answering, and a client that is waiting for an answer or reading one frame is no longer counted as silent past the liveness window. ([cx-platform-store#192](https://github.com/cx-home/cx-platform-store/issues/192))
- A `since` with `wait-ms` on a served journal no longer asks the daemon every 2 ms: a 30-second wait with no append sends 60 requests, and an append made mid-wait is answered within 3 ms. ([cx-platform-store#195](https://github.com/cx-home/cx-platform-store/issues/195))
- Fixed: the trace loops and the experiment switch `CX_STORE_X192` left from finding a liveness defect are out of `cx store-serve`; the sweeper runs no trace pass and the daemon's log carries no trace line. ([cx-platform-store#196](https://github.com/cx-home/cx-platform-store/issues/196))
- A journal `append-all` with its close now costs 368 to 380 ns a record, against a limit of 420, and peaks at 17.08 MB at 768,000 records; a test holds both limits. ([cx-platform-store#197](https://github.com/cx-home/cx-platform-store/issues/197))
- Fixed: a race in installing the run directory, seen when two handles published to one stream under load, is closed; four store test files that failed when four test runs shared one machine now pass, with no assert loosened. ([cx-platform-store#198](https://github.com/cx-home/cx-platform-store/issues/198))
- `cx store-serve` no longer grows by 4.1 KB resident for each entry while it serves a run's page appends: after 12,000 records its footprint is 11.7 MB, 0.29 KB an entry. ([cx-platform-store#199](https://github.com/cx-home/cx-platform-store/issues/199))
- On a `file://` store, a put, get and delete of 60 blobs now leaves 0.87 MB more resident than the put alone, where it left 6.88 MB, and `put-blob` takes a `durability` option: at `none` a put costs 0.33 ms and a delete 0.67 ms, where each waited 6 to 7 ms on the device. ([cx-platform-store#200](https://github.com/cx-home/cx-platform-store/issues/200))
- `cx store-serve` takes `--exit-on-stdin-eof`, and the store group test starts its daemons with it, so a daemon ends when the test that started it is killed instead of running on. ([cx-platform-store#201](https://github.com/cx-home/cx-platform-store/issues/201))
- Fixed: `audit:emit` over a store wire on a journal attached with `lane: 'run'` no longer fails with CXER5029 at the `cx:audit` head, so a sync run over the wire on a store first synced locally completes. ([cx-platform-store#203](https://github.com/cx-home/cx-platform-store/issues/203))
- `cx store-serve` can leave a named feature token out of its offer (`[offer withhold="..."]`), so a test can run a current daemon as an older one; the connector's older-daemon case now runs instead of being skipped. ([cx-platform-store#204](https://github.com/cx-home/cx-platform-store/issues/204))
- The validity pass of `audit:emit` on a well-formed record now costs 7,695 instructions an emit, where it cost about 349,000; a record the fast pass does not accept still takes the full check. ([cx-platform-store#206](https://github.com/cx-home/cx-platform-store/issues/206))
- A sweep that compacts now grows peak memory by at most 0.75 MB on the test's blob set (704,512 to 770,048 B in 20 of 20 runs on each of three machines), where it read 835,584 to 901,120 B against a 1 MB bound. ([cx-platform-store#207](https://github.com/cx-home/cx-platform-store/issues/207))
- Fixed: a first `sync:run` keeps 384 KB live after page 60, under the connector's 450,000 B limit; a deferred append's cut bodies had raised it to 479 KB. ([cx-platform-store#208](https://github.com/cx-home/cx-platform-store/issues/208))
- Fixed: a second `sync:run` over a 12,000-record index allocates 222 MB, 4.51x the run at 2,400 records, where a change to the `put-doc` hash path had added about 56 MB and taken it to 5.58x. ([cx-platform-store#209](https://github.com/cx-home/cx-platform-store/issues/209))
- Fixed: a deadlock between the replication group's applier and a backup image, each holding one of the store's lock and the run directory's lock and waiting for the other. ([cx-platform-store#210](https://github.com/cx-home/cx-platform-store/issues/210))
- Fixed: a read-only open no longer cuts a live writer's active log, which let the next append overwrite committed records; a read-only open now writes nothing to the store. ([cx-platform-store#211](https://github.com/cx-home/cx-platform-store/issues/211))
- Journal `append-all` and `put-doc` at durability `none` now add 0.125 MB and 0.156 MB to the peak of a 12,000-record `sync:run`, where they added about 1.25 MB and 0.75 MB. ([cx-platform-store#212](https://github.com/cx-home/cx-platform-store/issues/212))
- `audit:emit` to a `file://` journal at `durability: 'background'` now costs 5.70 us a record, where it cost about 26 us. ([cx-platform-store#213](https://github.com/cx-home/cx-platform-store/issues/213))
- Fixed: after a power loss a store at `durability: 'background'` or `'none'` no longer refuses to open as damaged when every flushed record is intact; all 400 played power losses now open, where 33 were refused. ([cx-platform-store#214](https://github.com/cx-home/cx-platform-store/issues/214))
- Fixed: when an open cuts the active log, the cut is now synced before it replaces the log, so a second power loss or a full disk at any step leaves every flushed record readable. ([cx-platform-store#215](https://github.com/cx-home/cx-platform-store/issues/215))
- Fixed: a second unfinished flush at the same offset no longer writes over the bytes the open kept from the first one; each kept file holds its own bytes. ([cx-platform-store#216](https://github.com/cx-home/cx-platform-store/issues/216))
- The reopen's chain walk now stops at the log's end when a sealed run's last record is missing (23 log records read where it read 276), and a test plays a head that differs from the sealed run's. ([cx-platform-store#217](https://github.com/cx-home/cx-platform-store/issues/217))
- A journal append of an event that holds an atom now costs 1.02x the same event with a string in the atom's place, where it cost 6.84x; the stored bytes, address and chain hash are unchanged. ([cx-platform-store#218](https://github.com/cx-home/cx-platform-store/issues/218))
- `store:get-doc` on 1,000 small documents now allocates 6,436,868 B, where it allocated 71,460,868 B, and `journal:append-all` is back inside its step budget. ([cx-platform-store#219](https://github.com/cx-home/cx-platform-store/issues/219))
- Fixed: a journal append whose log write fails now answers CXER1116 with the entry's `seq=` and `held=true`, and the held entry is written once by the next commit or the close; before, the caller was told the append had failed and the entry still reached the log. ([cx-platform-store#220](https://github.com/cx-home/cx-platform-store/issues/220))
- Fixed: a journal `append-all` refused on a failed log write no longer reaches the log with the next commit; the batch is dropped, or, when it cannot be taken out alone, held whole and answered CXER1116 with `held=true`. ([cx-platform-store#221](https://github.com/cx-home/cx-platform-store/issues/221))
- The background flusher no longer holds the store's operation lock for about 20 ms while a journal install rotates the log: in 25 runs its longest hold is 0.20 ms and no commit takes more than 8.6 ms. ([cx-platform-store#222](https://github.com/cx-home/cx-platform-store/issues/222))
- Fixed: a store whose pack file passes 2 GiB opens again; a kept store of 32,000,000 journal records reads back with none unequal or missing, and packs past 4 GiB are tested. ([cx-platform-store#223](https://github.com/cx-home/cx-platform-store/issues/223))
- Fixed: a journal stream's list of sealed runs is no longer rewritten whole at every seal, so memory for each record no longer rises as the stream grows; append time a record at 12 million records is held to at most 1.40x its figure at 768,000. ([cx-platform-store#224](https://github.com/cx-home/cx-platform-store/issues/224))
- Fixed: a crash in the background fold's commit when a pack reopen or release emptied the pack list under it; the test that crashed 1 run in 6 now passes 20 of 20. ([cx-platform-store#225](https://github.com/cx-home/cx-platform-store/issues/225))
- Fixed: a store whose active log passes 2 GiB opens again; 12, 48 and 100 million records written by journal `append-all` each read back whole after a close and a reopen. ([cx-platform-store#226](https://github.com/cx-home/cx-platform-store/issues/226))
- No change: at 6,144,000 journal appends in pages of 200, peak memory at `durability: full` reads within 1 MB of `barrier` (-0.08 MB, the middle of five alternating pairs). ([cx-platform-store#194](https://github.com/cx-home/cx-platform-store/issues/194))

#### Platform products: network, files, flow, XAP, fabric, connectors

- Added `http-client:sse-state`, which reports whether an SSE source is open, its heartbeat count and last event id, so a `[?receive]` drain can tell a clean close from a dead connection. ([cx-core-code#147](https://github.com/cx-home/cx-core-code/issues/147))
- `[?receive]` on a `[ws-conn]` now drains in bounded batches with a deadline, and `http-client:ws-state` reports whether it is open, the peer's close code and heartbeats. ([cx-core-code#148](https://github.com/cx-home/cx-core-code/issues/148))
- Fixed: `http-client:close` on a server-side `[sse-stream]`, `[exchange]` or `[ws-conn]` now really closes the connection, and a later `send-event` raises CXER4544. ([cx-core-code#149](https://github.com/cx-home/cx-core-code/issues/149))
- The connector can now read and write OpenPGP-encrypted and signed files for SFTP transport, decrypting and verifying them without the key appearing in the deployment document. ([cx-core-code#158](https://github.com/cx-home/cx-core-code/issues/158))
- Fixed: a third `PUT /api/user` on the Conduit XAP no longer answers 500; an empty body text such as `[note '']` is no longer lost when stored. ([cx-core-code#211](https://github.com/cx-home/cx-core-code/issues/211))
- Fixed: the HTTP client now returns an error for a body shorter than its `Content-Length`, or a chunked body with no terminator, instead of a complete 200. ([cx-core-code#331](https://github.com/cx-home/cx-core-code/issues/331))
- Fixed: the HTTP client now returns an error for an unframed body cut by a connection reset or a TLS close without `close_notify`, instead of a complete 200. ([cx-core-code#332](https://github.com/cx-home/cx-core-code/issues/332))
- Fixed: `ws-connect` and `sse-connect` now return an error (`CXER4526`) for a response head cut by a reset instead of an open connection. ([cx-core-code#333](https://github.com/cx-home/cx-core-code/issues/333))
- Fixed: closing a TLS connection no longer swaps the process's SIGPIPE handler. ([cx-core-code#335](https://github.com/cx-home/cx-core-code/issues/335))
- Fixed: when the HTTP client's idle connection pool is full, it now evicts the least recently used connection instead of making every new request open a fresh one. ([cx-core-code#336](https://github.com/cx-home/cx-core-code/issues/336))
- A `[$connector:walk]` over a declared `kind=stream` `protocol=sse` gateway now works, resuming with Last-Event-ID, instead of failing with CXER0140. ([cx-platform-connector#32](https://github.com/cx-home/cx-platform-connector/issues/32))
- A connector gateway declared `kind=stream` `protocol=ws` now executes: one WebSocket dial per drain, with close codes and a 16 MiB frame ceiling. ([cx-platform-connector#33](https://github.com/cx-home/cx-platform-connector/issues/33))
- The Google Workspace connector (Sheets, Drive and Docs behind one sign-in) is complete, with a test suite that runs without network against recorded responses. ([cx-platform-connector#34](https://github.com/cx-home/cx-platform-connector/issues/34))
- The Google Sheets connector reads and writes ranges, creates and shares sheets, so a Sheet can be a migration source or sink; confirmed against live Google. ([cx-platform-connector#35](https://github.com/cx-home/cx-platform-connector/issues/35))
- The Google Drive connector lists, uploads, downloads, shares and exports files, and can poll a folder as a source; confirmed against live Google. ([cx-platform-connector#36](https://github.com/cx-home/cx-platform-connector/issues/36))
- The Google Docs connector reads a document's text and structure as cx nodes, writes documents, and builds tables from records; confirmed against live Google. ([cx-platform-connector#37](https://github.com/cx-home/cx-platform-connector/issues/37))
- `connector:walk` now documents that it answers pages whole, and the new `walk-each` hands each page to a callback as it is read, holding only that page. ([cx-platform-connector#38](https://github.com/cx-home/cx-platform-connector/issues/38))
- Fixed: a put through `kind=sftp` or `kind=ftp` now writes the intent's `[data]` instead of an empty file. ([cx-platform-connector#40](https://github.com/cx-home/cx-platform-connector/issues/40))
- Fixed: `kind=sftp` now applies its classification table to module errors instead of passing them through unchanged. ([cx-platform-connector#41](https://github.com/cx-home/cx-platform-connector/issues/41))
- Fixed: the first query of a cached SQLite statement after a schema change now returns the new columns, such as one added by `ALTER TABLE ADD COLUMN`. ([cx-platform-db#11](https://github.com/cx-home/cx-platform-db/issues/11))
- Fixed: `[par]` workers sharing one SQLite handle no longer race on its cached statements and fail with SQLITE_MISUSE. ([cx-platform-db#12](https://github.com/cx-home/cx-platform-db/issues/12))
- Fabric gains a multi-writer, geo-distributed durable plane: partitioned sequencers built on the store's consensus core. ([cx-platform-fabric#5](https://github.com/cx-home/cx-platform-fabric/issues/5))
- Streams now have schema evolution: a pipeline whose `out=` adds an optional field passes, and one that removes a field is refused. ([cx-platform-fabric#7](https://github.com/cx-home/cx-platform-fabric/issues/7))
- Fixed: a fabric claim read from a parsed document, such as `[from 'sha2-256:...']`, is no longer read as empty and refused. ([cx-platform-fabric#9](https://github.com/cx-home/cx-platform-fabric/issues/9))
- Fixed: `fabric_receive` no longer stops matching a lambda pattern after a dead-letter because of how memory happened to be laid out. ([cx-platform-fabric#10](https://github.com/cx-home/cx-platform-fabric/issues/10))
- Fixed: the first XSP attach after `fabric-serve` starts no longer sometimes hangs without an answer or refusal. ([cx-platform-fabric#13](https://github.com/cx-home/cx-platform-fabric/issues/13))
- Streams now have schema evolution: a pipeline whose `out=` adds an optional field passes, and one that removes a field is refused. ([cx-platform-flow#33](https://github.com/cx-home/cx-platform-flow/issues/33))
- `cx integration` now keeps one record of each integration, its flows, field mappings and runs, generating prose, data and diagram from one source. ([cx-platform-flow#34](https://github.com/cx-home/cx-platform-flow/issues/34))
- Fixed: `cx integration compile FIELD_MAP.cxd -o DIR` now writes its output to `DIR` instead of writing nothing and exiting 0. ([cx-platform-flow#35](https://github.com/cx-home/cx-platform-flow/issues/35))
- Fixed: `cx migration status` now finds the measure row when `measure.cxd` holds a single pin. ([cx-platform-flow#36](https://github.com/cx-home/cx-platform-flow/issues/36))
- `cx migration measure-check` gains an `--accept` option that records a confirmed regression as the project's new baseline. ([cx-platform-flow#38](https://github.com/cx-home/cx-platform-flow/issues/38))
- Fixed: `cx migration` no longer misreads an unquoted `pins.cxd` sha such as `0e16367` as a number, so the pin matches its measure row. ([cx-platform-flow#39](https://github.com/cx-home/cx-platform-flow/issues/39))
- Fixed: `cx flow serve` now gives acts the env and subprocess grants they were given, including with `--allow-all`. ([cx-platform-flow#40](https://github.com/cx-home/cx-platform-flow/issues/40))
- Fixed: an act in `flow serve` whose runner was granted `--allow-env` is no longer denied with E_CAP_DENIED. ([cx-platform-flow#41](https://github.com/cx-home/cx-platform-flow/issues/41))
- Fixed: the host that starts a delegated flow intent now records the intent's emission. ([cx-platform-flow#42](https://github.com/cx-home/cx-platform-flow/issues/42))
- Flow steps can now be performed by a person, an agent or a peer through the performer axis. ([cx-platform-flow#43](https://github.com/cx-home/cx-platform-flow/issues/43))
- Fixed: when an SMTP bound refuses a transaction partway through a message, the server now answers once instead of sending two to four replies. ([cx-platform-mail#11](https://github.com/cx-home/cx-platform-mail/issues/11))
- The HTTP/1.1 server parser now accepts two keep-alive PUTs on one connection and pipelined POST, PUT and PATCH requests with bodies. ([cx-platform-net#24](https://github.com/cx-home/cx-platform-net/issues/24))
- Fixed: TCP accepts in `cxnet` now close the accepted descriptor when socket setup fails, such as after a client reset before accept. ([cx-platform-net#28](https://github.com/cx-home/cx-platform-net/issues/28))
- Fixed: an ftps data connection now resumes the control connection's TLS session, so a vsftpd, ProFTPD or FileZilla server left at its defaults accepts transfers and listings instead of answering 522. ([cx-platform-net#30](https://github.com/cx-home/cx-platform-net/issues/30))
- Fixed: the file-drop, saas-sync and scheduled-batch reference apps now decode bytes explicitly, since `$string` of a bytes value writes its CX literal. ([cx-platform-reference#9](https://github.com/cx-home/cx-platform-reference/issues/9))
- A real-time social reference app and a multi-node load harness are added to the reference apps, with measured rows checked on each re-pin. ([cx-platform-reference#10](https://github.com/cx-home/cx-platform-reference/issues/10))
- The reference apps now read current state with `xap:state` instead of folding the journal on every request. ([cx-platform-reference#11](https://github.com/cx-home/cx-platform-reference/issues/11))
- A business-user load path is added to the reference apps, with a validation report, staging and promote, in a new `spreadsheet-load` project. ([cx-platform-reference#12](https://github.com/cx-home/cx-platform-reference/issues/12))
- The db-cdc reference app now reconciles legacy data against CX during the overlap period. ([cx-platform-reference#13](https://github.com/cx-home/cx-platform-reference/issues/13))
- A new `reverse-sync` reference project keeps the legacy database current with CX as the writer. ([cx-platform-reference#14](https://github.com/cx-home/cx-platform-reference/issues/14))
- The five flow reference projects now carry an `integration.cxd` record of each integration, its flows, field mappings and runs. ([cx-platform-reference#16](https://github.com/cx-home/cx-platform-reference/issues/16))
- The migration kit is complete: a scaffold, a ladder with a check at each rung, status as a query, and a primer for newcomers. ([cx-platform-reference#17](https://github.com/cx-home/cx-platform-reference/issues/17))
- The migration proofs now run against MySQL: db-cdc capture and reconcile, reverse-sync and bulk load. ([cx-platform-reference#18](https://github.com/cx-home/cx-platform-reference/issues/18))
- The reference apps now show schema evolution on streams: contracts as `.cxs`, declared streams, stamped events and the compatibility chain at the consumer. ([cx-platform-reference#19](https://github.com/cx-home/cx-platform-reference/issues/19))
- Secrets gains further custody rungs for providers, with the runner signing key and connector credentials as consumers. ([cx-platform-secrets#2](https://github.com/cx-home/cx-platform-secrets/issues/2))
- The xap host and flow runner now resolve the runner's signing key and connector credentials through a secrets handle (`handle:...`), never an opts value or the document. ([cx-platform-xap#9](https://github.com/cx-home/cx-platform-xap/issues/9))
- Web Push (RFC 8030/8291/8292) and a service worker now work on the xap web surface, with delivery verified in Chrome, Firefox and Safari, including iOS home-screen install. ([cx-platform-xap#21](https://github.com/cx-home/cx-platform-xap/issues/21))
- Fixed: `[$xap:serve]` now renders every declared panel on `GET /surface`, the first `/events` frame and `/surface/<name>`, not only the first component's view. ([cx-platform-xap#28](https://github.com/cx-home/cx-platform-xap/issues/28))
- Fixed: a journal-bound xap runtime now folds appends made by other runtimes on its stream, so three nodes over one journal no longer diverge. ([cx-platform-xap#29](https://github.com/cx-home/cx-platform-xap/issues/29))
- Fixed: a commit catch-up no longer moves the cursor over an entry a lagging replica has not delivered, so the runtime folds it. ([cx-platform-xap#30](https://github.com/cx-home/cx-platform-xap/issues/30))
- Fixed: a commit's catch-up no longer stops at a lagging replica's head, so entries below the commit now fold. ([cx-platform-xap#31](https://github.com/cx-home/cx-platform-xap/issues/31))
- Fixed: the deployment host boots its connector, flow-runner, webhook, sync and identity drivers again instead of refusing with CXER4907 "registered no boot". ([cx-platform-xap#32](https://github.com/cx-home/cx-platform-xap/issues/32))
- Connectors get an incremental-sync contract: per-source resumable cursors with exactly-once effect, and polling-diff capture as the portable baseline for any source. ([cx-private#1434](https://github.com/cx-home/cx-private/issues/1434))
- New `sftp` module with SSH transport, key and password auth, directory walk, resumable get/put/rename/delete, and the connector kit's `kind=sftp` transport. ([cx-private#1457](https://github.com/cx-home/cx-private/issues/1457))
- New `ftp` module for FTP and FTPS (explicit and implicit TLS) with passive mode and resumable transfers, plus the connector kit's `kind=ftp` transport. ([cx-private#1458](https://github.com/cx-home/cx-private/issues/1458))
- The connector kit's `kind=db` now runs against every database backend the build carries (sqlite, postgres, mysql), refuses a missing backend by name, and the backend list is an open registry. ([cx-private#1459](https://github.com/cx-home/cx-private/issues/1459))
- The connector kit gains `kind=imap` (read a mailbox folder by UID with MODSEQ as the resume point) and `kind=smtp` (send messages as a verb), built on the `imap` and `smtp` modules. ([cx-private#1462](https://github.com/cx-home/cx-private/issues/1462))
- The connector kit gains `kind=bus`: a message bus (NATS through the fabric bridge) as a transport, with subjects as the address, stream sequence as the page cursor and publish as the verb. ([cx-private#1463](https://github.com/cx-home/cx-private/issues/1463))
- Fixed: `[$xap:serve]` now refuses a `runtime:` value that is neither an error nor a runtime handle (such as a map or string) instead of serving it. ([cx-private#1510](https://github.com/cx-home/cx-private/issues/1510))
- Fixed: `$net:listen` accepts port 0 so a program can bind an ephemeral port and read the chosen port from `$net:local-addr`, as the net spec describes. ([cx-private#1551](https://github.com/cx-home/cx-private/issues/1551))
- `cx-platform/secrets` gains further keystore custody options, including a `keychain` capability, and the flow runner's signing key and the XAP host snapshot key are now read through it. ([cx-private#1945](https://github.com/cx-home/cx-private/issues/1945))
- A spreadsheet-load reference app now validates an uploaded sheet, stages it, and promotes it; bad rows are reported and nothing lands until the sheet is corrected. ([cx-private#1984](https://github.com/cx-home/cx-private/issues/1984))
- A reference app reconciles a legacy database with CX during the overlap, naming rows changed or deleted outside change capture, and drift returns to zero on the next cycle. ([cx-private#1985](https://github.com/cx-home/cx-private/issues/1985))
- A reference app makes CX the writer and keeps the legacy database current, so each write in CX appears in the legacy table exactly once. ([cx-private#1986](https://github.com/cx-home/cx-private/issues/1986))
- Stream schemas now have a compatibility rule: a pipeline that adds an optional field passes, and one that removes a field is refused with CXER4938 naming the field. ([cx-private#1987](https://github.com/cx-home/cx-private/issues/1987))
- Each integration now has one record of its flows, field mappings and runs, from which prose, data and a diagram are produced at three scopes. ([cx-private#1989](https://github.com/cx-home/cx-private/issues/1989))
- Fixed: the TLS client no longer fails the handshake when given a CA file and the server asks for an optional client certificate. ([v#78](https://github.com/cx-home/v/issues/78))
- Fixed: a cx https client with no client certificate now reads the expected `CXER4526` against a listener that requires one, instead of `CXER4512`. ([v#81](https://github.com/cx-home/v/issues/81))
- Fixed: `net.ssh2` public-key login now works against OpenSSH for RSA and ECDSA P-256 PEM keys, so sftp key-path login works in a cx binary. ([v#109](https://github.com/cx-home/v/issues/109))
- Fixed: on Linux a TLS client write to a connection the peer has closed with `net.mbedtls` now returns an error instead of ending the process with SIGPIPE. ([v#110](https://github.com/cx-home/v/issues/110))
- Fixed: on Linux a blocked `accept()` woken by a listener close no longer takes a connection from a later listener that reuses the same fd number. ([v#111](https://github.com/cx-home/v/issues/111))
- Fixed: on Linux a TLS client write to a peer-closed connection with `net.openssl` now returns an error instead of ending the process with SIGPIPE. ([v#112](https://github.com/cx-home/v/issues/112))
- No change to the default: the http-json-echo c10k p99 difference was measured and accepted as the new baseline. ([cx-platform-net#27](https://github.com/cx-home/cx-platform-net/issues/27))
- No change: the fabric floor-group failover test panic did not recur on a rerun of the same code, so it was closed as a flaky test. ([cx-private#1506](https://github.com/cx-home/cx-private/issues/1506))
- Fixed: a `kind=bus` publish followed by a drain in one process against a served fabric no longer reads `delivered=0` with `head=1`. ([cx-platform-connector#45](https://github.com/cx-home/cx-platform-connector/issues/45))
- Fixed: a `kind=bus` drain through a consumer group over a served fabric no longer fails on its second page with CXER4926. ([cx-platform-connector#46](https://github.com/cx-home/cx-platform-connector/issues/46))
- A `kind=bus` gateway with `ack=on-process` over a served fabric now commits a processed message exactly once and redelivers an unprocessed one to the group's next consumer; its kept subscription retries on a fresh link after the daemon restarts. ([cx-platform-connector#47](https://github.com/cx-home/cx-platform-connector/issues/47))
- Fixed: a `kind=bus` link opened for one attempt over a served fabric is now closed when the attempt answers, instead of holding a daemon connection until the process exits. ([cx-platform-connector#48](https://github.com/cx-home/cx-platform-connector/issues/48))
- Fixed: a `kind=bus` walk over a served fabric now hands pages of the walk's `size=`, as the embedded tier does, instead of pages capped at the daemon's pending window. ([cx-platform-connector#49](https://github.com/cx-home/cx-platform-connector/issues/49))
- Fixed: a consumer that dies on a later page of a kept-subscription `kind=bus` walk now spends a delivery attempt on the message it died on, so at `max-deliveries=1` that message is dead-lettered and not delivered again. ([cx-platform-connector#50](https://github.com/cx-home/cx-platform-connector/issues/50))
- Fixed: a `kind=bus` gateway with `ack=on-receive` or `on-process` and no `group=` no longer passes validation and then fails every drain with a spent retry budget. ([cx-platform-connector#51](https://github.com/cx-home/cx-platform-connector/issues/51))
- Fixed: `connector:walk-each` no longer hands a failed page to its function and answers `[walked pages=1 rows=0]`; the failed page is the walk's answer. ([cx-platform-connector#52](https://github.com/cx-home/cx-platform-connector/issues/52))
- Fixed: a `kind=db` gateway now binds `:size` in a paginated statement, so the documented keyset shape `LIMIT :size` walks on SQLite and Postgres, and a parameter that cannot be bound is refused at open. ([cx-platform-connector#53](https://github.com/cx-home/cx-platform-connector/issues/53))
- Fixed: a `kind=bus` message larger than the wire's 16 MiB frame and inside the declared 64 MiB bound no longer answers the retryable CXER6307 over a served fabric. ([cx-platform-connector#54](https://github.com/cx-home/cx-platform-connector/issues/54))
- A `kind=bus` publish over a served fabric no longer costs 17 to 50 ms a message or grows the client with every publish; a test holds the client's growth from 10,000 to 100,000 messages to 256 B a message and its peak to 56 MB. ([cx-platform-connector#55](https://github.com/cx-home/cx-platform-connector/issues/55))
- Fixed: over a served store, `sync:status` answers the committed watermark instead of an empty one, and `sync:pause` and `sync:resume` are no longer refused with CXER0271. ([cx-platform-connector#56](https://github.com/cx-home/cx-platform-connector/issues/56))
- Fixed: `connector:readout` now counts a feature's audit records when the host's journal is on a served store, instead of answering zero calls with no error. ([cx-platform-connector#57](https://github.com/cx-home/cx-platform-connector/issues/57))
- Fixed: a long-lived `kind=bus` consumer over a served fabric no longer grows with every drain and walk (it passed 1 GB after 1,000 walks); growth is now held to at most 20 KB a call, served and embedded. ([cx-platform-connector#59](https://github.com/cx-home/cx-platform-connector/issues/59))
- Fixed: a deployment's `[timeout per-attempt=]` and the transport timeout now bound each `kind=http` attempt, so a stalled page is cut and the declared retry runs. ([cx-platform-connector#63](https://github.com/cx-home/cx-platform-connector/issues/63))
- With `auth=client-credentials`, a token the vendor revokes before its expiry (401 `invalid_token`) is now dropped, minted again once and the call sent again once; a second 401 refuses `CXER6313`, and `connector:token {force: true}` forces a mint. ([cx-platform-connector#64](https://github.com/cx-home/cx-platform-connector/issues/64))
- `walk` and `walk-each` now have a documented resume point, so a restarted walk continues at the next page instead of reading every page again, in every paging style. ([cx-platform-connector#66](https://github.com/cx-home/cx-platform-connector/issues/66))
- Fixed: a `kind=http` response over the 64 MiB body bound is now refused `CXER6323` after one attempt, instead of being downloaded five times and answered as an exhausted retry. ([cx-platform-connector#67](https://github.com/cx-home/cx-platform-connector/issues/67))
- Fixed: `walk-each` now refuses a page over the 100,000-item bound with `CXER6324` before it hands the page to the callback, not after. ([cx-platform-connector#68](https://github.com/cx-home/cx-platform-connector/issues/68))
- Fixed: an act verb not declared `idempotent=true` is no longer sent again on a 500, so the record is not written twice. ([cx-platform-connector#69](https://github.com/cx-home/cx-platform-connector/issues/69))
- `connector:run`, `walk` and `walk-each` take `{pace: <duration>}`: a walk that meets the deployment's `[budget]` waits for the vendor window instead of stopping with `CXER6307`. ([cx-platform-connector#70](https://github.com/cx-home/cx-platform-connector/issues/70))
- `kind=http` now walks a next-page URL carried in the response body and a cursor carried in the POST body; a next link to another origin is refused `CXER6320`. ([cx-platform-connector#71](https://github.com/cx-home/cx-platform-connector/issues/71))
- New `auth=refresh-token`: the kit presents the stored refresh token through `oidc:refresh` and writes a rotated one back to its credential handle before the new access token is used. ([cx-platform-connector#72](https://github.com/cx-home/cx-platform-connector/issues/72))
- Fixed: `connector:apply` and `connector:listed` no longer answer a walk whose page failed (`[outcome fail=]`) as a clean list of pages. ([cx-platform-connector#73](https://github.com/cx-home/cx-platform-connector/issues/73))
- Fixed: a sync restarted after a crash in mid-append now appends the already-appended deltas again as `op=:change` with the prior address, never as second creates; an uncommitted tail past 100,000 entries refuses the run with `CXER6407`. ([cx-platform-connector#74](https://github.com/cx-home/cx-platform-connector/issues/74))
- Fixed: `sync:run` no longer commits a run whose source page failed as complete, so the watermark does not advance over a failed read. ([cx-platform-connector#76](https://github.com/cx-home/cx-platform-connector/issues/76))
- Fixed: the `transport` map of a `kind=http` gateway (user-agent, proxy, TLS, timeout) now reaches every request, set at `open` and overridable key by key per call. ([cx-platform-connector#77](https://github.com/cx-home/cx-platform-connector/issues/77))
- Fixed: a sync whose host store is a placed store now answers the store's own `CXER5012` before its first commit, instead of committing a watermark and refusing every later run with `CXER6403`. ([cx-platform-connector#78](https://github.com/cx-home/cx-platform-connector/issues/78))
- Fixed: a 503 from the token endpoint at a mid-walk mint is now retried and the walk goes on; an `invalid_client` answer is still refused at once. ([cx-platform-connector#79](https://github.com/cx-home/cx-platform-connector/issues/79))
- Fixed: a deployment's sync bounds `max-bytes` and `max-refused` are now applied to a run, which is refused before it appends, instead of being accepted and ignored. ([cx-platform-connector#80](https://github.com/cx-home/cx-platform-connector/issues/80))
- Fixed: with `style=body-cursor`, a request body that is not a JSON object is now refused `CXER6301` instead of being replaced by `{}` on page 2. ([cx-platform-connector#82](https://github.com/cx-home/cx-platform-connector/issues/82))
- `sync:run` takes `pace` and hands it to the walk it makes, so a sync under a deployment `[budget]` waits for the vendor window instead of stopping with `CXER6307`. ([cx-platform-connector#83](https://github.com/cx-home/cx-platform-connector/issues/83))
- Fixed: on a `kind=db` gateway, a refusal from `plan` inside `run` now reaches the caller with its own code and writes its audit records, instead of `CXER6311` and no record. ([cx-platform-connector#84](https://github.com/cx-home/cx-platform-connector/issues/84))
- Fixed: a `kind=db` outcome carrying a `fail=` code that no class row names is now a refusal (`CXER6307`, not retryable) instead of a success. ([cx-platform-connector#85](https://github.com/cx-home/cx-platform-connector/issues/85))
- Fixed: in a sync, one record whose `version=` is not an instant is now refused on its own and the run completes, instead of the whole run failing with a raw `CXER3301`. ([cx-platform-connector#86](https://github.com/cx-home/cx-platform-connector/issues/86))
- Fixed: the four reference connector scenarios `bulk-export`, `crm-rest`, `graphql-catalog` and `legacy-soap` match their expected output again, and the connector's own checks now run every reference scenario. ([cx-platform-connector#87](https://github.com/cx-home/cx-platform-connector/issues/87))
- Fixed: the served sync cases for a stream synced locally and then served no longer fail with `CXER5029` and `CXER4610`, and the file now runs in the connector's real-socket test step. ([cx-platform-connector#90](https://github.com/cx-home/cx-platform-connector/issues/90))
- Fixed: `plan` now checks each field of a `[row]` for a credential handle, so a handle in a row's second field is refused `CXER6310` instead of written. ([cx-platform-connector#94](https://github.com/cx-home/cx-platform-connector/issues/94))
- Fixed: a paced walk no longer lands one arrival more than `max` in one vendor window; a page admitted at the window's tail now gets the guard too. ([cx-platform-connector#96](https://github.com/cx-home/cx-platform-connector/issues/96))
- Fixed: a refused page of rows now rolls back its transaction, so later writes in the same `connector:session` are written, on sqlite, postgres and mysql. ([cx-platform-connector#98](https://github.com/cx-home/cx-platform-connector/issues/98))
- Fixed: `connector:schema-of` no longer reports a WSDL with one operation as empty or drops the type of a GraphQL schema with one type of one field. ([cx-platform-connector#99](https://github.com/cx-home/cx-platform-connector/issues/99))
- Fixed: `connector:session` on postgres and mysql no longer begins a transaction before its first call, so no connection sits idle in a transaction. ([cx-platform-connector#100](https://github.com/cx-home/cx-platform-connector/issues/100))
- Fixed: mysql change capture of a table whose only column is an `ENUM` or a `SET` now decodes its inserts, deletes and updates instead of answering every row as an err. ([cx-platform-connector#101](https://github.com/cx-home/cx-platform-connector/issues/101))
- Fixed: a bus `publish` of an event with no fields, only its topic, is now published instead of refused `CXER4920`. ([cx-platform-connector#102](https://github.com/cx-home/cx-platform-connector/issues/102))
- Fixed: `[$sql-exec-many]` over named rows on SQLite no longer binds a wrong field value in some calls, which refused the insert as UNIQUE on a key not in the table. ([cx-platform-db#19](https://github.com/cx-home/cx-platform-db/issues/19))
- Fixed: on a served fabric, a poll right after `subscribe` now reads the backlog the subscribe reply counts, instead of nothing. ([cx-platform-fabric#14](https://github.com/cx-home/cx-platform-fabric/issues/14))
- Fixed: on a served fabric, a poll right after an ack, a credit grant or the connection's own publish now reads what is owed to it, as the embedded tier does. ([cx-platform-fabric#15](https://github.com/cx-home/cx-platform-fabric/issues/15))
- Fixed: on a placed mount, a poll right after a group subscribe now reads the committed entry instead of nothing. ([cx-platform-fabric#16](https://github.com/cx-home/cx-platform-fabric/issues/16))
- Fixed: on a placed mount, a subscribe right after the connection's own acknowledged publish now replies with a head that counts it. ([cx-platform-fabric#17](https://github.com/cx-home/cx-platform-fabric/issues/17))
- Fixed: on a placed mount, a group poll right after the connection's own publish now hands the entry when the stream's group leader is not the daemon the mount names. ([cx-platform-fabric#18](https://github.com/cx-home/cx-platform-fabric/issues/18))
- Fixed: an embedded group subscription now charges a delivery attempt on each entry it hands after an ack, so with `max-deliveries=1` an entry held by a consumer that dies is dead-lettered, not redelivered. ([cx-platform-fabric#19](https://github.com/cx-home/cx-platform-fabric/issues/19))
- Fixed: a served publish above the 16 MiB frame limit is now refused `CXER4939`, naming the size and the bound, and the connection stays open; a daemon with a raised limit delivers the larger event. ([cx-platform-fabric#20](https://github.com/cx-home/cx-platform-fabric/issues/20))
- Fixed: a served fabric client now releases a closed remote handle; 1,000 open, publish and close cycles keep under 5 KB a cycle, where each cycle kept about 66 KB. ([cx-platform-fabric#21](https://github.com/cx-home/cx-platform-fabric/issues/21))
- Fixed: a fabric daemon with placement no longer keeps a descriptor for each group drain; after a 200-drain warm-up its memory grows by under 10 MB over the next 200 drains and its descriptors stay within 2 of the start. ([cx-platform-fabric#22](https://github.com/cx-home/cx-platform-fabric/issues/22))
- Fixed: the fabric daemon now answers a ping without taking the server lock, so clients that ping often can no longer starve the liveness sweeper or stall a stream's writer. ([cx-platform-fabric#25](https://github.com/cx-home/cx-platform-fabric/issues/25))
- Fixed: a rolling upgrade's hand-over of a group from one fabric node to the next now stays under 500 ms on a loaded box, where it read 1,434 ms. ([cx-platform-fabric#28](https://github.com/cx-home/cx-platform-fabric/issues/28))
- Fixed: a group's tenure holder now releases as soon as its last subscriber leaves, without leaving a closed client socket open in the placed daemon. ([cx-platform-fabric#29](https://github.com/cx-home/cx-platform-fabric/issues/29))
- A test now holds the fabric daemon's connection writer to batched socket writes: 1,002 queued frames leave in 1 write and 32,000 in 32. The one-write-a-frame writer had already been replaced. ([cx-platform-fabric#30](https://github.com/cx-home/cx-platform-fabric/issues/30))
- Fixed: a drain on a placed fabric daemon no longer receives nothing within its 3,000 ms receive on a loaded box, and the test's failure message now quotes the ack's error. ([cx-platform-fabric#31](https://github.com/cx-home/cx-platform-fabric/issues/31))
- Fixed: a served fabric subscriber reading large events is no longer closed as "outbound queue wedged"; the pump now pauses a connection at 16 MB queued and resumes it at 8 MB, so a walk of 100 events of 4 MB completes. ([cx-platform-fabric#35](https://github.com/cx-home/cx-platform-fabric/issues/35))
- Fixed: on a served fabric with a raised daemon bound, an event larger than 16 MB no longer stops delivery of itself and every event behind it. ([cx-platform-fabric#37](https://github.com/cx-home/cx-platform-fabric/issues/37))
- Fixed: a flow run resumed from the command line keeps its run id. ([cx-platform-flow#44](https://github.com/cx-home/cx-platform-flow/issues/44))
- Fixed: flow corpus cases flow-031 (stream list order) and flow-185 (a `?fn` calling a let-bound `?fn`) pass again; the corpus reads 230 passed, 0 failed. ([cx-platform-flow#45](https://github.com/cx-home/cx-platform-flow/issues/45))
- Fixed: a request to a served flow host no longer times out on a busy box while a native library loads; the host's POST is a no-wait enqueue, and the slowest POST in ten runs was 149 ms. ([cx-platform-flow#46](https://github.com/cx-home/cx-platform-flow/issues/46))
- Fixed: 21 `session-` builtins called with too few arguments now answer `CXER0100` naming the builtin instead of ending the process. ([cx-platform-identity#5](https://github.com/cx-home/cx-platform-identity/issues/5))
- Fixed: `io:update-file` over http and https now refuses a stale update with `CXER3417` instead of overwriting, as the other five address forms do. ([cx-platform-net#31](https://github.com/cx-home/cx-platform-net/issues/31))
- Fixed: over http and https, `io:update-file` of an absent file no longer creates it, and a raced `io:append-file` no longer drops the other writer's lines, on a server that ignores `If-Match` on `PUT`. ([cx-platform-net#32](https://github.com/cx-home/cx-platform-net/issues/32))
- Fixed: an accepted socket now answers its `local-addr` and `remote-addr`, and a dialed socket's `local-addr` answers its own end, not the peer's, for tcp, tls and unix sockets. ([cx-platform-net#34](https://github.com/cx-home/cx-platform-net/issues/34))
- Fixed: 53 `net-` and `http-` builtins called with too few arguments now answer `CXER0100` naming the builtin instead of ending the process. ([cx-platform-net#35](https://github.com/cx-home/cx-platform-net/issues/35))
- Fixed: a served fabric daemon no longer records an identity session it never reads for each connection, which kept about 4.4 KB reachable a connection; the fix is in cx-platform-fabric and the store is unchanged. ([cx-platform-store#160](https://github.com/cx-home/cx-platform-store/issues/160))
- Fixed: a package signature now covers the whole manifest (`CXER4882`), only a publisher you named is accepted (`CXER4888`), and every required package is verified by the same chain. ([cx-platform-xap#33](https://github.com/cx-home/cx-platform-xap/issues/33))
- Fixed: `pkg-seal` now stamps the release's own toolchain string into a package, not the pre-release one, and `check-contract-revision` refuses a stamp that differs from `VERSION`. ([cx-platform-xap#34](https://github.com/cx-home/cx-platform-xap/issues/34))
- Fixed: the XAP host's actor check on a session act now reads the dial list under the grants lock, closing a data race with a dial being published. ([cx-platform-xap#36](https://github.com/cx-home/cx-platform-xap/issues/36))
- Fixed: the XAP host no longer admits a claimed `actor=` through a revoked dial; the claim is answered 403 `CXER-XSP-AUTH-PRINCIPAL-MISMATCH`. ([cx-platform-xap#37](https://github.com/cx-home/cx-platform-xap/issues/37))
- Fixed: a revoked dial no longer pins the trust-ramp level. ([cx-platform-xap#38](https://github.com/cx-home/cx-platform-xap/issues/38))
- Fixed: `[$xap-state]` called with too few arguments now answers `CXER0100` instead of ending the process. ([cx-platform-xap#40](https://github.com/cx-home/cx-platform-xap/issues/40))
- Files are now read, written and updated the same way across local paths, `http(s)`, `ftp`, `ftps`, `sftp` and `s3`: all 21 read, write and update cells and all 27 error cases pass against five real servers. ([cx-private#2125](https://github.com/cx-home/cx-private/issues/2125))

#### Language bindings

- Fixed: the Go binding's binary AST reader now reads the wide container tags and refuses a length count that the bytes cannot hold. ([cx-binding-go#3](https://github.com/cx-home/cx-binding-go/issues/3))
- The Go binding's binary AST reader now reads path, match and modify nodes and the table record. ([cx-binding-go#4](https://github.com/cx-home/cx-binding-go/issues/4))
- Fixed: the Python binding's binary AST reader now reads the wide container tags and refuses a length count that the bytes cannot hold. ([cx-binding-python#2](https://github.com/cx-home/cx-binding-python/issues/2))
- The Python binding's binary AST reader now reads path, match and modify nodes and the table record. ([cx-binding-python#3](https://github.com/cx-home/cx-binding-python/issues/3))
- Fixed: the Rust binding's binary AST reader now reads the wide container tags and refuses a length count that the bytes cannot hold. ([cx-binding-rust#3](https://github.com/cx-home/cx-binding-rust/issues/3))
- The Rust binding's binary AST reader now reads path, match, modify and iterator nodes, hole nodes and the table record. ([cx-binding-rust#4](https://github.com/cx-home/cx-binding-rust/issues/4))

#### Command line, tooling and packaging

- Fixed: the warning about cx-looking flags after the program file no longer fires for arguments after a `--` end-of-options marker. ([cx-core-code#144](https://github.com/cx-home/cx-core-code/issues/144))
- Added lint rule CX-L020: `cx lint` now reports a pure `[?def]` whose body calls an impure builtin or def, instead of leaving it to fail at run time with CXER0233. ([cx-core-code#195](https://github.com/cx-home/cx-core-code/issues/195))
- Fixed: `cx integration` now prints a single-string answer as its text, so `--format=markdown` and `--format=mermaid` output is no longer a quoted CX string. ([cx-core-code#206](https://github.com/cx-home/cx-core-code/issues/206))
- Fixed: `cx secrets put` now seals the whole of a multi-line value read from stdin, such as a JSON key file, not just its first line. ([cx-core-code#207](https://github.com/cx-home/cx-core-code/issues/207))
- Fixed: an executable made by `cx build` now finds the `cx:` self-host members reached through `[?lib 'cx-stdlib/cx']`, matching `cx PROG.cx`. ([cx-core-code#247](https://github.com/cx-home/cx-core-code/issues/247))
- Fixed: `cx build` now refuses a module whose `def` body does not parse, as `cx` already does at load. ([cx-core-code#275](https://github.com/cx-home/cx-core-code/issues/275))
- Fixed: `cx fmt` now formats `[par N]`, `[par max]` and any clause after a comprehension's yield instead of declining them. ([cx-core-data#85](https://github.com/cx-home/cx-core-data/issues/85))
- Fixed: `cx fmt` now formats `[?for-map ...]`, `[?for-array ...]` and other directive comprehensions instead of handing them back unformatted. ([cx-core-data#86](https://github.com/cx-home/cx-core-data/issues/86))
- Fixed: `make pin` now installs the built cx as `.pin/bin/cx` and keeps the previous one as `.pin/prev/cx`. ([cx-examples#409](https://github.com/cx-home/cx-examples/issues/409))
- The editor-support payloads for nvim-treesitter and mason are prepared at every release; the mason pull request opens automatically once mason's popularity threshold is met. ([cx-private#958](https://github.com/cx-home/cx-private/issues/958))
- Fixed: `cx fmt` now formats more files that have comments inside map values and after declaration-only map entries instead of declining with CXER0301. ([cx-private#1436](https://github.com/cx-home/cx-private/issues/1436))
- `cx build --native PROG.cx -o OUT -- ARG...` now passes the arguments to the training run, so programs that read `$env:argv` can be built natively. ([cx-private#1950](https://github.com/cx-home/cx-private/issues/1950))
- Fixed: `cx build` now carries a program's local `[?lib]` modules inside the output binary, so it runs when moved away from its sources. ([cx-private#1951](https://github.com/cx-home/cx-private/issues/1951))
- Fixed: a program built with `cx build` now takes its `--allow-*` grants when it runs, as `cx PROG.cx` does, instead of fixing them at build time. ([cx-private#1958](https://github.com/cx-home/cx-private/issues/1958))
- `cx migration new` scaffolds a migration project with a ladder of checks, status as a query, and a newcomer's primer; a fresh walk to production took 33 minutes. ([cx-private#1990](https://github.com/cx-home/cx-private/issues/1990))
- `make columnar-cx` now builds a single `cx-columnar` binary with the columnar store and the postgres and mysql engines, so a legacy-database load runs as one process. ([cx-private#2003](https://github.com/cx-home/cx-private/issues/2003))
- The CX tree-sitter grammar, the Vim and Neovim filetype, and a parser for Neovim's shipped ABI are now in the tree. ([cx-private#2041](https://github.com/cx-home/cx-private/issues/2041))
- The release now renders a Mason package file for the `cx` server pinned to each release tag, and a check confirms the editor submissions are accounted for. ([cx-private#2042](https://github.com/cx-home/cx-private/issues/2042))
- The Python binding is now published to PyPI as a release step. ([cx-private#2043](https://github.com/cx-home/cx-private/issues/2043))
- `cx` can now be installed with Homebrew: `brew tap cx-home/cx` then `brew install cx-home/cx/cx`, published as a release step. ([cx-private#2044](https://github.com/cx-home/cx-private/issues/2044))
- The playground's engine version line now shows the same build sha that the native `cx --version` prints. ([cx-private#2053](https://github.com/cx-home/cx-private/issues/2053))
- Fixed: `install-nvim.sh` now points `CX_BIN` at where the cx binary is actually built, or at `cx` on PATH, and refuses with exit 2 when neither exists. ([cx-tooling#5](https://github.com/cx-home/cx-tooling/issues/5))
- Fixed: an executable from `cx build` or `cx build --native` can now load a library whose name `cx.lock` maps to an `https://` address, instead of answering CXER0210 "links no http client". ([cx-core-code#347](https://github.com/cx-home/cx-core-code/issues/347))
- `cx lock` now fetches each `https://` library and writes its hash, a second run changes nothing, and a changed remote file is refused with CXER0209; the lockfile spec and the loader now agree on registered names and library forms. ([cx-core-code#348](https://github.com/cx-home/cx-core-code/issues/348))
- Fixed: `cx.lock` is now read from beside the program's source file, not from the working directory; a failed library fetch answers CXER0219 and a missing network grant CXER0271. ([cx-core-code#357](https://github.com/cx-home/cx-core-code/issues/357))
- `cx --version` now prints the stamp of the V compiler that built it beside the V fork commit, so a reading names its compiler. ([cx-core-code#409](https://github.com/cx-home/cx-core-code/issues/409))
- `cx version --embedded` prints each module the binary embeds with the sha256 of its text and its repository commit, one line for each of the 106 names `cx stdlib list` prints. ([cx-private#2166](https://github.com/cx-home/cx-private/issues/2166))

#### Documentation, site and examples

- The guide's first page is now "What is CX?": it opens on what CX is and the axiom, then seven figures drawn from the registry when the page is built (data and code as two halves of one form; each output is the next input; the same pattern at every size; code runs only when allowed; an agent writes a document, not an action; one source, two ways to run; and every library and platform component by name, each linked to its page). The axiom's wording changed. ([cx-private#2178](https://github.com/cx-home/cx-private/issues/2178))
- Fixed: the `strings:slice` documentation now states the real rule (1-based, end inclusive), and an end below 1 gives an empty string. ([cx-core-code#189](https://github.com/cx-home/cx-core-code/issues/189))
- Added Go ledgers for the 127 Exercism exercises; the Rust half was dropped. ([cx-examples#236](https://github.com/cx-home/cx-examples/issues/236))
- Added a side-by-side Programming-Idioms page with 362 cx snippets for 367 idioms, shown beside Python. ([cx-examples#238](https://github.com/cx-home/cx-examples/issues/238))
- The 583 example ports were independently reviewed on a 60-port sample, and the comparison page's wording about who wrote them was corrected. ([cx-examples#251](https://github.com/cx-home/cx-examples/issues/251))
- Added RE2's exhaustive test log (5,716,884 rows) to the conformance suite as a separate long-running check (`make conformance-long`). ([cx-examples#311](https://github.com/cx-home/cx-examples/issues/311))
- Added six enterprise-hardening suites: concurrency stress, endurance soak, Wycheproof, number round-trips, time zones and HTTP smuggling, with every gap they found closed. ([cx-examples#375](https://github.com/cx-home/cx-examples/issues/375))
- Added an endurance soak suite; a 24-hour run found no subject whose memory grows. ([cx-examples#378](https://github.com/cx-home/cx-examples/issues/378))
- Fixed: the llhttp conformance suite no longer includes a test that graded the harness rather than the parser. ([cx-examples#390](https://github.com/cx-home/cx-examples/issues/390))
- Every example ledger now compares against a PGO+LTO build of Python 3.12 and records which Python build it used. ([cx-examples#392](https://github.com/cx-home/cx-examples/issues/392))
- Added an xlsx row to the ledgers: read and write of a 5x200k workbook compared with python-calamine, XlsxWriter and excelize. ([cx-examples#401](https://github.com/cx-home/cx-examples/issues/401))
- The migration primer now describes the scaffold's code-file todo bodies, in a new subsection called "The programs". ([cx-platform-flow#37](https://github.com/cx-home/cx-platform-flow/issues/37))
- The DBeaver and psql sample now has an SSL variant on the same data, with a `run-ssl.sh` script and README section. ([cx-platform-reference#28](https://github.com/cx-home/cx-platform-reference/issues/28))
- The ABI documentation now names all four wasm control functions and which layer each belongs to, so the data-profile wasm surface is stated rather than accidental. ([cx-private#1132](https://github.com/cx-home/cx-private/issues/1132))
- New reference connector `crm-rest` shows a REST connector end to end: OAuth client-credentials and bearer auth, all four pagination styles, two deployments, two tenants and discovery. ([cx-private#1466](https://github.com/cx-home/cx-private/issues/1466))
- New reference connector `orders-db` shows a database as a connector transport: a cursor-column walk, a sync watermark, changes recorded in the journal and a live view, over a sqlite file. ([cx-private#1467](https://github.com/cx-home/cx-private/issues/1467))
- New reference connector `inbound-webhook` shows the connector kit's inbound direction: signature verification, replay dedup, 429 back-pressure and events written to the journal. ([cx-private#1468](https://github.com/cx-home/cx-private/issues/1468))
- New reference connector `graphql-catalog` shows a GraphQL connector with its own connection-style pagination, operation names in the audit record, and introspection as discovery. ([cx-private#1469](https://github.com/cx-home/cx-private/issues/1469))
- New reference connector `legacy-soap` shows a SOAP connector: envelopes, WS-Security UsernameToken, faults classified into the closed error set, and a WSDL turned into a package skeleton. ([cx-private#1470](https://github.com/cx-home/cx-private/issues/1470))
- New reference connector `order-pipeline` shows a flow orchestrating crm-rest and orders-db verbs with events over a message bus, a compensation step, an approval step and incremental sync. ([cx-private#1472](https://github.com/cx-home/cx-private/issues/1472))
- New reference example `bulk-export` shows an async bulk export: submit, status and download verbs ordered by a flow's `until` polling step. ([cx-private#1492](https://github.com/cx-home/cx-private/issues/1492))
- The workload comparison now records cx, Python 3.12 and Go side by side on one machine for the 21 workload rows and the Benchmarks Game programs, as measured numbers only. ([cx-private#1935](https://github.com/cx-home/cx-private/issues/1935))
- Each cx-home repository's README now states how much of it is written in cx, and a `.gitattributes` marks cx files, since GitHub's language statistics cannot count cx. ([cx-private#1954](https://github.com/cx-home/cx-private/issues/1954))
- The playground's six triple examples now use the graph module's `[$graph:match]`, and the "pattern over elements" caveat is removed. ([cx-private#2014](https://github.com/cx-home/cx-private/issues/2014))
- The playground has a dataset box: paste a CSV or pick a sample table, then run a `cx pivots` query on it. ([cx-private#2026](https://github.com/cx-home/cx-private/issues/2026))
- The report card is now published on the site from one data file, with every head-to-head match and a summary. ([cx-private#2030](https://github.com/cx-home/cx-private/issues/2030))
- The report card now has a "Where cx shines" block beside the worst misses, listing the measures where cx is clearly ahead. ([cx-private#2031](https://github.com/cx-home/cx-private/issues/2031))
- The report card now shows "cx ahead" and "cx behind" multipliers, or "parity", in place of the ratio column. ([cx-private#2032](https://github.com/cx-home/cx-private/issues/2032))
- The report card now gives a graded target to 37 language-interpreted matches that had none. ([cx-private#2056](https://github.com/cx-home/cx-private/issues/2056))
- The report card's as-of date now comes from the newest graded row on each regeneration, and new rows carry formatted numbers. ([cx-private#2064](https://github.com/cx-home/cx-private/issues/2064))
- The release report card is now published from the repository's own site on every release merge, instead of from a personal artifact link that went stale. ([cx-private#2113](https://github.com/cx-home/cx-private/issues/2113))
- The report card now gains a row whenever an issue closes on a measured result, and the rows missing since 12-01 were added. ([cx-private#2114](https://github.com/cx-home/cx-private/issues/2114))
- The report card now has a short section comparing cx native with Python on the same program; spectral-norm runs about 123x faster as native. ([cx-private#2115](https://github.com/cx-home/cx-private/issues/2115))
- New guide page explaining when to use interpreted cx and when to use native, and that they are the same program in two forms. ([cx-private#2117](https://github.com/cx-home/cx-private/issues/2117))
- The report card's "cx native vs Go" comparison now uses the faster Go programs for five programs, so the time headline drops from 1.98x to about 1.0x. ([cx-private#2118](https://github.com/cx-home/cx-private/issues/2118))
- New guide page on querying a cx store with standard SQL tools over the PostgreSQL wire protocol, linked from the store documentation. ([cx-private#2122](https://github.com/cx-home/cx-private/issues/2122))
- No change to the language: a quoted string already keeps unknown backslash sequences, so write `'\b\d+'` as it stands; the `re` documentation now says so. ([cx-core-code#190](https://github.com/cx-home/cx-core-code/issues/190))
- The release notes, the changelog head, the 25 repository pages, the why page, the README, the FAQ and the comparison page no longer hedge about speed, maturity or parallel work, and a docs voice check now refuses a hedge or an uncited number. ([cx-private#2127](https://github.com/cx-home/cx-private/issues/2127))
- The guide has a new section, "Write a library and share it": a library loaded by file path, by `https://` pinned in `cx.lock`, and as a signed package, run interpreted and built native, with all 13 command blocks replayed by the build. ([cx-private#2129](https://github.com/cx-home/cx-private/issues/2129))
- Fixed: guide section 19 now says what `cx lock` does for an `https://` library: it fetches it and writes its `sri`, and `cx lock --check` never fetches and exits 1 on drift. ([cx-private#2145](https://github.com/cx-home/cx-private/issues/2145))

#### V toolchain and garbage collector

- Fixed: a crash in the codec overlay lookup under seven concurrent threads (`idem_records`); 20 of 20 runs of the hammer test are now clean. ([cx-core-code#209](https://github.com/cx-home/cx-core-code/issues/209))
- Fixed: a rare crash (signal 11) in the collector's free, seen about once in eight runs of one test on the CLI binary. ([cx-core-code#246](https://github.com/cx-home/cx-core-code/issues/246))
- Fixed: call resolution's three thread-local maps are now scanned by the garbage collector. ([cx-core-code#289](https://github.com/cx-home/cx-core-code/issues/289))
- Fixed: lazily built stdlib tables are no longer freed once the collector's data-segment scan skips `u64` storage. ([cx-core-code#291](https://github.com/cx-home/cx-core-code/issues/291))
- Fixed: on x86-64 the garbage collector no longer frees a young object held by a long-lived object, which made a store group test fail. ([cx-platform-store#75](https://github.com/cx-home/cx-platform-store/issues/75))
- Fixed: the garbage collector bug that crashed the store's leaseholder read tests on Linux x86-64 with a segmentation fault. ([cx-platform-store#76](https://github.com/cx-home/cx-platform-store/issues/76))
- Fixed: shared libraries built with `-shared` no longer export the whole V standard library; `libcx-core`, the embed `libcx` and `libcx_arrow` now export only `cx_` and `vgc_` symbols. ([cx-private#1439](https://github.com/cx-home/cx-private/issues/1439))
- Fixed: the collector's use-after-free check no longer reports thousands of false catches on Linux when glibc's per-thread arenas sit between the collector's own. ([cx-private#2011](https://github.com/cx-home/cx-private/issues/2011))
- A regression test now guards against binary-trees memory growth caused by an earlier collector change, after peak memory rose from 327 to 496 MB. ([cx-private#2017](https://github.com/cx-home/cx-private/issues/2017))
- Fixed: `-gc e` no longer frees a local slice of an array that another object owns, which corrupted the owner. ([cx-private#2023](https://github.com/cx-home/cx-private/issues/2023))
- Fixed: the collector no longer treats pointer-free V constants and globals as roots, so a dropped 12 MB array is now freed. ([cx-private#2062](https://github.com/cx-home/cx-private/issues/2062))
- Fixed: the garbage collector now compiles under MSVC, with replacements for the GNU inline assembly and frame-address builtins, instead of falling back to no GC. ([v#22](https://github.com/cx-home/v/issues/22))
- Fixed: the collector's conservative stack scan no longer lets stale stack slots keep large dead structures alive when compiler frame layout shifts. ([v#46](https://github.com/cx-home/v/issues/46))
- The collector now has a native-linkage interface: native code can attach and detach threads, pin objects, enter safe regions and poll for collection stops, so natively built programs stay sound. ([v#47](https://github.com/cx-home/v/issues/47))
- `os.Process` now reports a finished child's user time, system time and peak memory after `wait()` or `is_alive()`, using `wait4` on Unix and `GetProcessTimes` on Windows. ([v#48](https://github.com/cx-home/v/issues/48))
- Fixed: `-usecache` layers are now reusable in multi-module programs; cached layers were being rejected because type indices are global to the program. ([v#49](https://github.com/cx-home/v/issues/49))
- Fixed: a large object allocated during a collection cycle is no longer kept past the sweep that should have freed it. ([v#50](https://github.com/cx-home/v/issues/50))
- Fixed: the collector's parallel sweep no longer leaves a stale stack word that made walker counts differ by one span between one and eight walkers. ([v#51](https://github.com/cx-home/v/issues/51))
- Fixed: the native-attach collector test no longer fails on loaded Linux runners; it now waits until the polling loop has seen a stop. ([v#53](https://github.com/cx-home/v/issues/53))
- Fixed: the aged-push collector test now checks walk steps per push rather than timing, so it no longer fails on busy Linux runners. ([v#54](https://github.com/cx-home/v/issues/54))
- Fixed: a pointer stored with `m[k] = v` into a long-lived map is no longer swept while the map still holds it. ([v#57](https://github.com/cx-home/v/issues/57))
- Fixed: committed memory no longer climbs over a steady batch-write workload; freed spans are reused across batches so committed bytes level off near the working set. ([v#58](https://github.com/cx-home/v/issues/58))
- Fixed: the collector's grow-gate test now counts collections up to the same point in both runs, so it passes again. ([v#59](https://github.com/cx-home/v/issues/59))
- Fixed: the collector's stack scan now reads every byte offset, so an object referenced from an unaligned stack slot is no longer freed while in use. ([v#60](https://github.com/cx-home/v/issues/60))
- Fixed: a short-lived thread now returns its cached memory on exit; after 5,000 spawned threads, resident memory is about 4 MB instead of 145 MB. ([v#65](https://github.com/cx-home/v/issues/65))
- Fixed: the eight collector tests that failed at -O1 and -O2 under the Nix build environment's fortify hardening now pass. ([v#66](https://github.com/cx-home/v/issues/66))
- Added a schedule-perturbation mode (`VGC_PERTURB`) that inserts random yields at channel operations and safepoints, and the collector stress tests now run under it. ([v#67](https://github.com/cx-home/v/issues/67))
- Fixed: the collector no longer hangs when joining its worker pool in an AddressSanitizer build. ([v#68](https://github.com/cx-home/v/issues/68))
- Fixed: `-gc e` programs now start on Linux; the collector's address tables cover 256 TB, so allocation no longer fails with out of memory at the first allocation. ([v#69](https://github.com/cx-home/v/issues/69))
- Fixed: a map index store under the `-gc e` write barrier no longer generates C with a missing assignment, which broke the gcc build. ([v#71](https://github.com/cx-home/v/issues/71))
- Fixed: the `-autofree` compiler output test now builds under `-gc e` instead of failing on an unknown collector symbol. ([v#72](https://github.com/cx-home/v/issues/72))
- Fixed: the collector no longer mistakes bytes of neighbouring stack slots for an address and keeps a dropped object alive, with under 2% extra instructions on all ten benchmark programs. ([v#74](https://github.com/cx-home/v/issues/74))
- Fixed: the collector's data-segment scan no longer treats pointer-free constants and globals as roots, so a 5 s duration constant no longer keeps a dropped 12 MB array alive. ([v#75](https://github.com/cx-home/v/issues/75))
- Fixed: a live thread no longer holds a partly used span for every size class it touched, cutting idle per-thread memory (the thread record fell from 1,920 B to 1,152 B). ([v#77](https://github.com/cx-home/v/issues/77))
- Fixed: threads started after a single-thread collection are now counted by the collector's pacer instead of hiding up to 1 MB each. ([v#79](https://github.com/cx-home/v/issues/79))
- Fixed: with the collector's young generation on, worker-thread results are no longer lost to a minor collection, so group-by sums are right (0 wrong in 100 runs, was 17). ([v#80](https://github.com/cx-home/v/issues/80))
- Fixed: results stored by an array of threads' `wait()` now go through the write barrier, so a young-generation collection during the join no longer sweeps them. ([v#82](https://github.com/cx-home/v/issues/82))
- Fixed: a store to a `mut` parameter or auto-heap local now gets a write barrier, so an old object no longer loses a record during a concurrent mark. ([v#83](https://github.com/cx-home/v/issues/83))
- Fixed: a concurrent collection no longer misses stores into pages whose card was set between cycles in the permanent regime. ([v#84](https://github.com/cx-home/v/issues/84))
- Fixed: collections no longer fault all 2,047 pages of an untouched data table on x86-64, so the data-touched test passes there. ([v#85](https://github.com/cx-home/v/issues/85))
- Fixed: the worker-chain collector test now sizes its thread count to the machine's thread limit instead of failing at 10,000 threads on the x86-64 box. ([v#86](https://github.com/cx-home/v/issues/86))
- Fixed: a heap pointer held only in a callee-saved register across a thread join, semaphore wait or socket wait is no longer freed while live. ([v#88](https://github.com/cx-home/v/issues/88))
- Fixed: on x86-64 a leftover register value no longer makes the collector keep a dropped object live; `vgc_perm_test` now passes 20 of 20 runs, was 18 of 20. ([v#90](https://github.com/cx-home/v/issues/90))
- Fixed: a crashing multi-threaded program no longer stays half-alive; the SIGSEGV handler now uses only async-signal-safe calls. ([v#91](https://github.com/cx-home/v/issues/91))
- Fixed: the collector's conservative stack scan no longer trips AddressSanitizer, so an ASan build no longer aborts at start-up. ([v#92](https://github.com/cx-home/v/issues/92))
- Fixed: with the young generation on, a young value stored into an old array or map buffer is now recorded, so `[par 28]` fannkuch-redux no longer gives wrong checksums or crashes. ([v#93](https://github.com/cx-home/v/issues/93))
- Fixed: freeing a large object explicitly now returns its span for reuse right away instead of holding it until the next sweep. ([v#96](https://github.com/cx-home/v/issues/96))
- Fixed: an explicit free of a large buffer no longer sometimes finds its allocation bit already cleared; frees lost from the count dropped from about 31 per 800,000 to zero. ([v#97](https://github.com/cx-home/v/issues/97))
- Fixed: a large object of 16 pages or more freed explicitly now returns its span to the pool at once instead of holding it until the next sweep. ([v#99](https://github.com/cx-home/v/issues/99))
- Fixed: when most allocating threads are blocked, one collection over the grow line no longer raises the collector's headroom to 8x the marked set. ([v#101](https://github.com/cx-home/v/issues/101))
- Fixed: the `vgc_const_word_test` and `vgc_slab_word_test` collector self-tests no longer fail when run alone, after a stale stack word was found to keep their object alive. ([v#102](https://github.com/cx-home/v/issues/102))
- Fixed: a capturing closure passed as an argument is now released when the callee only calls it, so its captured values no longer stay live; `closure.release` is also added. ([v#103](https://github.com/cx-home/v/issues/103))
- Fixed: three more shapes of capturing closure, including a call's used value and a local closure passed on, are now released; 200 calls capturing 1 MB went from +200 MB to under +1 MB. ([v#104](https://github.com/cx-home/v/issues/104))
- The collector now owns closure contexts, so a stored, returned, spawned or parked closure is freed when nothing refers to it. ([v#105](https://github.com/cx-home/v/issues/105))
- Fixed: method values no longer grow the collector's closure range unboundedly; 8,000,000 method values made with 1,000 live hold the owned range at 416 KB. ([v#106](https://github.com/cx-home/v/issues/106))
- Fixed: the collector's permanent-generation promotion no longer leaves missed objects under `VGC_PERM_CYCLE`; the verifier reads zero misses in 20 of 20 runs. ([v#113](https://github.com/cx-home/v/issues/113))
- Fixed: under `VGC_YOUNG=1`, an object aged while half-built no longer loses its later stores, and the verifier now counts misses at minor collections. ([v#114](https://github.com/cx-home/v/issues/114))
- An extra collection on a small heap now costs 11.9 M instructions, where it cost about 40 M. ([cx-core-code#392](https://github.com/cx-home/cx-core-code/issues/392))
- Fixed: the collector's one-thread pacing no longer falls into a slow mode in about 1 run in 5 of a connector walk, which took 1.8-2.9x the collections. ([cx-core-code#396](https://github.com/cx-home/cx-core-code/issues/396))
- Fixed: a collection-timed fault that made the guide build lose bindings or corrupt memory now and then; 0 failures in 80 runs under load and 0 in 48 with a 1 MB collection trigger. ([cx-core-code#407](https://github.com/cx-home/cx-core-code/issues/407))
- Fixed: a compiled `[?reduce]` over a fresh sequence no longer answers over another sequence when a collection runs during its `[init]`; the V compiler now guards the temporaries of an `if` expression whose branches unwrap a result. ([cx-core-code#434](https://github.com/cx-home/cx-core-code/issues/434))
- Fixed: a run with `VGC_GCTRACE=2` no longer hangs on a stop that waits on a libc lock; the test completes in about 4 s where it failed at 60 s. ([v#117](https://github.com/cx-home/v/issues/117))
- Under `VGC_YOUNG=1` the minor collections' peak heap now follows the small-heap pacing: the test row reads a 7 MB peak with the regime on and off, where it read 22 MB against 14 MB. ([v#118](https://github.com/cx-home/v/issues/118))
- Fixed: the concurrent cycle's back-off no longer judges a large collection against the start-up collection's pause, which had caused one 93 ms stop-the-world collection. ([v#119](https://github.com/cx-home/v/issues/119))
- Fixed: after a permanent epoch taken in the middle of a run, a later store into a permanent object is scanned again, so live data is no longer lost; the guide build lost it before. ([v#120](https://github.com/cx-home/v/issues/120))
- Fixed: `map.delete` now clears the deleted slot's value, so a long-lived map of pointers no longer keeps every deleted value alive. ([v#122](https://github.com/cx-home/v/issues/122))
- Fixed: a helper thread that allocates a small share of the bytes no longer counts as a second allocating thread and doubles the collector's headroom, which cost about 8 MB resident. ([v#123](https://github.com/cx-home/v/issues/123))
- A collection's cost on a mostly permanent heap is lower: the connector's walk by name retires 3,314,089 instructions a page against 3,392,508 by path, on 36.62 MB against 37.86 MB at 1,000 pages. ([v#124](https://github.com/cx-home/v/issues/124))
- Fixed: one allocating thread over a small live set no longer collects too often; the store's journal append takes a 6 MB headroom floor and a 12 MB heap cap, and appends 96,000 records in 50.4 ms against 51.1 ms for Python with sqlite3. ([v#125](https://github.com/cx-home/v/issues/125))
- Fixed: `sync.RwMutex` no longer marks itself made before `pthread_rwlock_init` runs, so a second thread's first lock no longer panics with EINVAL. ([v#127](https://github.com/cx-home/v/issues/127))
- Fixed: the collector's free no longer clears a bit in a candidate row that the epoch drop already unmapped, which crashed a second thread with signal 11. ([v#128](https://github.com/cx-home/v/issues/128))
- Fixed: under `-gc e` the compiler now emits the shadow guard for the temporaries of an `if`, `match` or `or` expression whose branches unwrap a result or option, so the collector no longer frees a live reference left at an unaligned stack address. ([v#129](https://github.com/cx-home/v/issues/129))
- A collection no longer walks every stack word a second time in its count phase; at 16,000 levels of recursion the count phase now costs 0.003 of the root scan, where it cost more than the scan itself. ([v#130](https://github.com/cx-home/v/issues/130))
- Fixed: a `cx` built on the current V fork again uses 4.01 KB of C stack a level of evaluator recursion, down from 5.13 KB, so a deep recursion's collection stop and its distance to the stack limit are back where they were. ([v#131](https://github.com/cx-home/v/issues/131))
- Fixed: under `-d vgc_cm_verify` the concurrent mark no longer reads 1 to 3 missed objects in four of cx's fused tests; three rounds of 409 test files read no miss. ([v#132](https://github.com/cx-home/v/issues/132))
- Fixed-size arrays of integers in the data segment, the collector's own 25 among them, are no longer scanned as roots, so an integer that looks like a heap address no longer keeps a dead object for a cycle. ([v#133](https://github.com/cx-home/v/issues/133))
- A settled collection over about 10 MB of built module code now costs 2.4 M instructions, down from 11.6 M, because built bodies are born permanent and the collector no longer traces them every cycle. ([v#134](https://github.com/cx-home/v/issues/134))
- Fixed: a third-party C compile that fails with no compiler output now reports its exit status instead of an empty `builder error:`, and four parallel links from an empty object cache no longer fail (0 of 80). ([v#135](https://github.com/cx-home/v/issues/135))
- Fixed: 8 or more allocating threads no longer stay at the collector's 256 KB headroom on one shared span's lock; `sql-roundtrips` at 28 `[par]` workers no longer takes 2,900 ms in place of 170 ms in some runs. ([v#136](https://github.com/cx-home/v/issues/136))
- Fixed: a `vgc_set_permanent` promotion now counts every permanent span, so born-permanent bytes stay in `vgc_perm_bytes` instead of dropping out at the first promotion. ([v#138](https://github.com/cx-home/v/issues/138))
- Fixed: a collection no longer sometimes runs its whole mark inside the stop-the-world pause on the allocating thread (11.8 to 16.0 ms at about 100 MB marked); in 48 runs no cycle paused over 5 ms. ([v#141](https://github.com/cx-home/v/issues/141))
- Fixed: under `-d vgc_cm_verify` the concurrent mark again reads no missed object in cx's parallel fused tests; three rounds of 462 test files read none. ([v#142](https://github.com/cx-home/v/issues/142))

#### Project process (the project's own build, test, merge and release machinery; not shipped)

- The WebAssembly stub check in `make check` now defines the ten mbedtls ECDSA symbols, so the core checks pass again. ([cx-core-code#159](https://github.com/cx-home/cx-core-code/issues/159))
- The test that checks every effect point refuses without a grant now runs the freshly built `cx` rather than a stale release binary. ([cx-core-code#216](https://github.com/cx-home/cx-core-code/issues/216))
- Two allocation tests no longer fail when a garbage collection runs inside their measuring window. ([cx-core-code#228](https://github.com/cx-home/cx-core-code/issues/228))
- The step-cost test cases no longer fail when run in parallel with other make fixtures on Linux. ([cx-core-code#244](https://github.com/cx-home/cx-core-code/issues/244))
- The benchmark comparison harness for the H2O and TPC-H query sets is now written in cx. ([cx-core-code#274](https://github.com/cx-home/cx-core-code/issues/274))
- The `set-contains-gap269-builtin-call-cost` test no longer fails on the first cold run of `make check`. ([cx-core-code#276](https://github.com/cx-home/cx-core-code/issues/276))
- Two cost-measuring tests (`prof-049`, `prof-052`) no longer fail under the merge checks' heavy load. ([cx-core-code#278](https://github.com/cx-home/cx-core-code/issues/278))
- The `columnar_build_kernel_test` no longer fails when the suite runs in parallel, where a built program answered bigger sums than the interpreter. ([cx-core-code#279](https://github.com/cx-home/cx-core-code/issues/279))
- The core repository's dependency pin now matches the data version its test corpus needs, so a checkout builds its corpus. ([cx-core-code#281](https://github.com/cx-home/cx-core-code/issues/281))
- The memory-gauge tests no longer fail when the merge checks run under heavy load. ([cx-core-code#286](https://github.com/cx-home/cx-core-code/issues/286))
- The `cli_umbrella_test` no longer fails intermittently across machines, though it passed when run alone. ([cx-core-code#287](https://github.com/cx-home/cx-core-code/issues/287))
- The `set_contains_cost_margin_test` no longer fails under the merge checks' heavy load. ([cx-core-code#288](https://github.com/cx-home/cx-core-code/issues/288))
- Fixed a test on x86-64 macOS that assumed 16 KB pages when checking the native link order's 512 KB bound. ([cx-core-code#290](https://github.com/cx-home/cx-core-code/issues/290))
- The `supervise.cxd` restart cases no longer receive only the first child-exited event under load. ([cx-core-code#292](https://github.com/cx-home/cx-core-code/issues/292))
- The `program-timeout-012b` test no longer fails with CXER0202 under load. ([cx-core-code#294](https://github.com/cx-home/cx-core-code/issues/294))
- The `cx --version` start-up memory test's `cli.order` bound was updated for the code start-up has gained. ([cx-core-code#295](https://github.com/cx-home/cx-core-code/issues/295))
- The `fused_differential_test` and `fused_cores_test` no longer fail on an 18-core machine where the fused load answered differently from the walker. ([cx-core-code#301](https://github.com/cx-home/cx-core-code/issues/301))
- The test for the warm `[par]` run of fannkuch-redux no longer fails intermittently; the warm run no longer learns or builds again. ([cx-core-code#317](https://github.com/cx-home/cx-core-code/issues/317))
- Fixed: a Linux build over a macOS-built V tree no longer fails to link with "undefined reference to tcc_delete". ([cx-core-code#318](https://github.com/cx-home/cx-core-code/issues/318))
- Fixed a test failure in the x86-64 full test suite; the suite now passes on the release head. ([cx-core-code#319](https://github.com/cx-home/cx-core-code/issues/319))
- Fixed a test failure in the x86-64 full test suite; it now reports no failures on the release head. ([cx-core-code#320](https://github.com/cx-home/cx-core-code/issues/320))
- Fixed a test failure in the x86-64 full test suite; it now reports no failures on the release head. ([cx-core-code#321](https://github.com/cx-home/cx-core-code/issues/321))
- Fixed a test failure in `deps_data_row_test` on x86-64; the full suite now passes all 252 tests. ([cx-core-code#322](https://github.com/cx-home/cx-core-code/issues/322))
- Fixed an x86-64 test failure: the native dispatch size limit was measured on arm64 and is now set per architecture. ([cx-core-code#325](https://github.com/cx-home/cx-core-code/issues/325))
- The HTTP pool's stale-connection test now waits on the server's close event instead of a fixed sleep, so it no longer fails under load. ([cx-core-code#337](https://github.com/cx-home/cx-core-code/issues/337))
- Fixed a test failure in the x86-64 full test suite (`native_fcomp_sum`); the suite now reports no failures. ([cx-core-code#338](https://github.com/cx-home/cx-core-code/issues/338))
- Fixed an intermittent test failure in the HTTP fault-injection test on Linux arm64 where a row received the previous row's answer. ([cx-core-code#340](https://github.com/cx-home/cx-core-code/issues/340))
- Fixed a failing profile test (`prof-049-float-field-step-cost`) on Linux arm64; it now passes 10 of 10 runs. ([cx-core-code#341](https://github.com/cx-home/cx-core-code/issues/341))
- Fixed a test (`prof-049`) that failed when the native cache already held the step functions' shapes. ([cx-core-code#343](https://github.com/cx-home/cx-core-code/issues/343))
- The core test for the core-data version row passes again on x86, after the core's pinned data row was corrected. ([cx-core-code#345](https://github.com/cx-home/cx-core-code/issues/345))
- Fixed a flaky JSON parser scratch-buffer test that read 7 of 8 stripes on a loaded machine. ([cx-core-data#79](https://github.com/cx-home/cx-core-data/issues/79))
- `make pin` now installs the built `cx` and passes it to both dependency sync and the compiler build, so it no longer needs a `cx` on PATH. ([cx-examples#410](https://github.com/cx-home/cx-examples/issues/410))
- Stress-corpus pass counts at widths 64 to 1000 are now recorded per build in a ledger file by `tools/stress_ledger.cx`. ([cx-examples#423](https://github.com/cx-home/cx-examples/issues/423))
- The endurance soak now covers a `[par]` program; a 24-hour run showed no resident-memory growth. ([cx-examples#424](https://github.com/cx-home/cx-examples/issues/424))
- The real-database test no longer switches the machine's active Docker context when it starts its VM, and stops the VM afterwards. ([cx-platform-db#13](https://github.com/cx-home/cx-platform-db/issues/13))
- Fixed: the fabric daemon tests now restart on a fresh port block after a lost bind instead of failing. ([cx-platform-fabric#6](https://github.com/cx-home/cx-platform-fabric/issues/6))
- Fixed: the store rebalance test no longer fails about one run in three, since it now fixes which voter holds the moved group's lease. ([cx-platform-store#34](https://github.com/cx-home/cx-platform-store/issues/34))
- Fixed: the `store_columnar_test` live-heap case no longer fails intermittently on a quiet machine. ([cx-platform-store#56](https://github.com/cx-home/cx-platform-store/issues/56))
- The store's rotation flush test now counts the flush correctly on Linux. ([cx-platform-store#70](https://github.com/cx-home/cx-platform-store/issues/70))
- The store's accept-loop fault test no longer miscounts a reset connection on Linux, and passes 20 runs in a row. ([cx-platform-store#72](https://github.com/cx-home/cx-platform-store/issues/72))
- The store's live-heap test now measures per-row growth across equal segments, so heap-expansion steps no longer fail it intermittently. ([cx-platform-store#74](https://github.com/cx-home/cx-platform-store/issues/74))
- The store's compaction test now waits for compaction to finish before it reads the log size, so it no longer fails under parallel builds. ([cx-platform-store#77](https://github.com/cx-home/cx-platform-store/issues/77))
- The store's keyed-writes check now measures child CPU time instead of wall-clock time, so it no longer fails under disk load. ([cx-platform-store#78](https://github.com/cx-home/cx-platform-store/issues/78))
- The store's group keep-lag test now checks the leader's applied index correctly, so it no longer fails on Linux x86-64. ([cx-platform-store#80](https://github.com/cx-home/cx-platform-store/issues/80))
- The store's node-join test now binds to loopback, passing the listener-bind check. ([cx-platform-store#81](https://github.com/cx-home/cx-platform-store/issues/81))
- The store's journal-gather test no longer fails under four parallel jobs on Linux arm64. ([cx-platform-store#82](https://github.com/cx-home/cx-platform-store/issues/82))
- The store's keep-lag test no longer fails under load when a leader briefly loses its lease. ([cx-platform-store#83](https://github.com/cx-home/cx-platform-store/issues/83))
- The store's open-chain test now counts lineage heads in the hot tier too, so it no longer reads 199 instead of 200 under load. ([cx-platform-store#84](https://github.com/cx-home/cx-platform-store/issues/84))
- The store's put-docs test now compiles on the main test line without the columnar define. ([cx-platform-store#95](https://github.com/cx-home/cx-platform-store/issues/95))
- The store's two-group test now answers the same rows as a single store on x86. ([cx-platform-store#97](https://github.com/cx-home/cx-platform-store/issues/97))
- The store's leaseholder test now waits until every voter has caught up instead of sleeping a fixed 3 seconds. ([cx-platform-store#100](https://github.com/cx-home/cx-platform-store/issues/100))
- The store's rebalance test now waits for the new leader's log line before reading the leader. ([cx-platform-store#106](https://github.com/cx-home/cx-platform-store/issues/106))
- The store's remote umbrella test no longer fails intermittently under full-suite load. ([cx-platform-store#139](https://github.com/cx-home/cx-platform-store/issues/139))
- The store's kept-registry test now classifies the new `put_pool` field, so it passes on store main. ([cx-platform-store#142](https://github.com/cx-home/cx-platform-store/issues/142))
- The store's top-N test now passes on Linux arm64 when the key column holds a null. ([cx-platform-store#143](https://github.com/cx-home/cx-platform-store/issues/143))
- The release step that checks packaged profiles now loads each staged `libcx-core` library and compares its codec list and feature flags with the build's own, instead of only checking the file exists. ([cx-private#1131](https://github.com/cx-home/cx-private/issues/1131))
- A new check verifies that every edit listed in a design decision's edit map has actually been made, so an unexecuted edit is reported instead of sitting unnoticed. ([cx-private#1329](https://github.com/cx-home/cx-private/issues/1329))
- Fixed: the changed-files test selector now fails loudly when its base revision cannot be resolved, instead of selecting nothing and reporting success. ([cx-private#1940](https://github.com/cx-home/cx-private/issues/1940))
- The streaming performance comparison now takes the median of several trials instead of a single sample, so a one-off 21% jump is no longer reported as a regression. ([cx-private#1942](https://github.com/cx-home/cx-private/issues/1942))
- The pre-merge checks now include the profile gate and the load-sensitive socket and umbrella tests that previously ran only after a merge. ([cx-private#1943](https://github.com/cx-home/cx-private/issues/1943))
- The verification run was brought under its 20-minute bound; the median of the last five quiet runs is now about 17 minutes. ([cx-private#1946](https://github.com/cx-home/cx-private/issues/1946))
- The version bump and tag scripts no longer touch files that moved out of this repository, and now stamp and check the files that actually carry the version. ([cx-private#1952](https://github.com/cx-home/cx-private/issues/1952))
- Fixed: the issue-label check no longer mistakes an IPv4 address in an issue's text for a version of the release line. ([cx-private#1955](https://github.com/cx-home/cx-private/issues/1955))
- The two container-run scripts (including the concurrency soundness check) were ported to cx, repaired for the current repository layout and run for real in a Linux container. ([cx-private#1956](https://github.com/cx-home/cx-private/issues/1956))
- Fixed: the public Site build now works on a clean machine with no existing cx, by using `make build-vcx` for the build step. ([cx-private#1970](https://github.com/cx-home/cx-private/issues/1970))
- The pre-merge check for the V binding now runs within its 20-minute time budget, measured as the median of five quiet runs. ([cx-private#2002](https://github.com/cx-home/cx-private/issues/2002))
- The memory check for `cx fmt` now measures a plain optimized build, so the profile-guided build's memory swing no longer fails unrelated changes. ([cx-private#2004](https://github.com/cx-home/cx-private/issues/2004))
- The concurrency soundness checks now stress `[par]` and parallel `[?map]` on every run, at 28 and 56 workers. ([cx-private#2016](https://github.com/cx-home/cx-private/issues/2016))
- The multi-core soundness checks now include a build under AddressSanitizer and UBSan that runs the stress corpus and the `[par]` rows. ([cx-private#2018](https://github.com/cx-home/cx-private/issues/2018))
- The project's own checks now run each component's suites on Linux x86-64 and arm64 in Docker. ([cx-private#2019](https://github.com/cx-home/cx-private/issues/2019))
- Every regression check now includes a multi-core load row, and a deliberately slowed program is caught at the 10% threshold. ([cx-private#2020](https://github.com/cx-home/cx-private/issues/2020))
- Fixed: two concurrency soundness runs on one machine no longer kill each other's servers; cleanup stops only the processes it started and a machine-wide lock serializes runs. ([cx-private#2021](https://github.com/cx-home/cx-private/issues/2021))
- The documentation vocabulary check no longer fails on the phrase "many jobs" in the shell reference page. ([cx-private#2028](https://github.com/cx-home/cx-private/issues/2028))
- The project's own checks now pass on Linux x86-64 and the run stays part of the checks. ([cx-private#2038](https://github.com/cx-home/cx-private/issues/2038))
- The project's own checks now pass on Linux arm64 and the run stays part of the checks. ([cx-private#2039](https://github.com/cx-home/cx-private/issues/2039))
- Fixed: `make precut` no longer refuses a clean version bump on depth-1 dependency clones whose history cannot see main. ([cx-private#2058](https://github.com/cx-home/cx-private/issues/2058))
- The core's data dependency now points at data that includes the grading function its corpus code calls. ([cx-private#2065](https://github.com/cx-home/cx-private/issues/2065))
- Fixed: a fresh machine can now make its first `cx` build; a new check covers the bootstrap path with no existing `cx`. ([cx-private#2066](https://github.com/cx-home/cx-private/issues/2066))
- Fixed: the selection-manifest check's self-test no longer reads the caller's forced-union setting, so it passes in an escalated run. ([cx-private#2071](https://github.com/cx-home/cx-private/issues/2071))
- Fixed: the sanitizer build of the `cx` command line is no longer refused by the portable-links check before any sanitizer run. ([cx-private#2072](https://github.com/cx-home/cx-private/issues/2072))
- Fixed: the package step now finds `cx-linux-arm64.tar.gz`, so the Linux arm64 wheel and Homebrew formula entry are no longer skipped. ([cx-private#2075](https://github.com/cx-home/cx-private/issues/2075))
- Fixed: the command-split check now passes inside the parallel pre-merge run by stripping the stale make jobserver, and names the failing run on error. ([cx-private#2076](https://github.com/cx-home/cx-private/issues/2076))
- Fixed: the site-index check no longer fails with "Bad file descriptor" inside the parallel pre-merge run, using the same jobserver fix. ([cx-private#2077](https://github.com/cx-home/cx-private/issues/2077))
- The native parallel-loop memory test no longer fails on the arm64 and x86-64 test machines; it now passes on all three. ([cx-private#2080](https://github.com/cx-home/cx-private/issues/2080))
- The address-sanitizer test build now starts and passes on macOS 26.6.2, where it previously hung at startup. ([cx-private#2084](https://github.com/cx-home/cx-private/issues/2084))
- Fixed: the cluster certificate-rotation test no longer reports lost data when the final read's records arrive out of order on a run with no pod restart. ([cx-private#2095](https://github.com/cx-home/cx-private/issues/2095))
- Fixed four failures in the full core test suite; the full suite now passes (226 of 226). ([cx-private#2096](https://github.com/cx-home/cx-private/issues/2096))
- Fixed two flaky core tests (`cli_order_trainer_test` and `set_contains_cost_margin_test`) that failed in the full suite under load. ([cx-private#2102](https://github.com/cx-home/cx-private/issues/2102))
- Fixed two flaky core tests (`fold_dead_acc_memory_test` and `set_contains_cost_margin_test`) that failed in the full suite. ([cx-private#2104](https://github.com/cx-home/cx-private/issues/2104))
- The timing-sensitive `set_contains_cost_margin_test` is now retried serially in the full suite, so it no longer fails under load. ([cx-private#2105](https://github.com/cx-home/cx-private/issues/2105))
- Fixed: a simulated run of the release chain's result step no longer writes false card-publish fault lines into the real claims file. ([cx-private#2116](https://github.com/cx-home/cx-private/issues/2116))
- Fixed a core test failure (`deps_data_row_test`) in the full suite; the full suite now passes (288 of 288). ([cx-private#2124](https://github.com/cx-home/cx-private/issues/2124))
- No change to shipped behavior: the http-json-echo c10k memory increase was recorded as an accepted new baseline in the re-pin check. ([cx-examples#413](https://github.com/cx-home/cx-examples/issues/413))
- The V binding's `make check` inside a merge of the front repository now takes about 61 s, down from 47 min. ([cx-binding-v#5](https://github.com/cx-home/cx-binding-v/issues/5))
- The memory-peak check in `native_par_park_free_test` no longer fails on x86-64, where it misread 4 KB pages; the whole core suite passes there again. ([cx-core-code#346](https://github.com/cx-home/cx-core-code/issues/346))
- Fixed: a build driven from the `cx` repository now reads the release tag from that repository, so a build at its annotated release tag stamps itself as a release and not as a development build. ([cx-core-code#356](https://github.com/cx-home/cx-core-code/issues/356))
- The fixture coverage check now counts the lockfile test as the cover for CXER0219, so `check-code-fixtures` passes again. ([cx-core-code#366](https://github.com/cx-home/cx-core-code/issues/366))
- `compiled_bok_memo_test` no longer depends on what the machine's native cache already holds. ([cx-core-code#367](https://github.com/cx-home/cx-core-code/issues/367))
- `native_bg_cache_test` no longer fails in builds that carry the in-memory C compiler: a key already built in memory now counts as cached. ([cx-core-code#405](https://github.com/cx-home/cx-core-code/issues/405))
- Fixed: `make cli-order` no longer hangs when the kit's directory does not exist yet; the relink lock is now held beside the directory. ([cx-core-code#416](https://github.com/cx-home/cx-core-code/issues/416))
- The `native_tcc_cc_later_test` now waits for the pack build queued at process exit and accepts it as a `cc` build, so it no longer fails where a tcc kit is present. ([cx-core-code#444](https://github.com/cx-home/cx-core-code/issues/444))
- Fixed: parallel `build-vcx` steps no longer fail with `portable-links: FAILED to set the install name`; the install-name step for `libcx.dylib` now runs inside the relink lock. ([cx-core-code#445](https://github.com/cx-home/cx-core-code/issues/445))
- Fixed: the build's source hash no longer reads the `tests/` directories where test runs write and remove binaries, so `libcx` no longer relinks in the middle of a merge check on an unchanged tree. ([cx-core-code#446](https://github.com/cx-home/cx-core-code/issues/446))
- The `module_by_name_by_path_test` wall bound is now read on up to four fresh pairs of runs and fails only when every pair misses 1.25x, so it no longer fails under load. ([cx-core-code#447](https://github.com/cx-home/cx-core-code/issues/447))
- The `native_par_pool_unit_test` slow-first-item row now counts the items that end while the slow one runs instead of reading wall time; it passed 20 of 20 runs under load. ([cx-core-code#452](https://github.com/cx-home/cx-core-code/issues/452))
- The two 16 MiB rows of `bytes_image_cost_test` now count processor instructions against a tighter 1.5x bar instead of reading wall time; they passed 20 of 20 runs under load. ([cx-core-code#458](https://github.com/cx-home/cx-core-code/issues/458))
- The HTTP client timeout test and the `set:contains` cost margin test no longer fail when the machine is loaded. ([cx-core-code#470](https://github.com/cx-home/cx-core-code/issues/470))
- The playground freshness check no longer reads a test's output file under `vcx/target` as engine source, so `test-playground-wasm-traps` passes when it runs after the core tests. ([cx-core-code#476](https://github.com/cx-home/cx-core-code/issues/476))
- Twenty core test files now name their fresh functions with the process id and the wall clock, so a name no longer collides with the native cache of an earlier run; `compiled_join_slices_test` failed 0 of 100 runs where it failed 32 of 100. ([cx-core-code#477](https://github.com/cx-home/cx-core-code/issues/477))
- The connector bus test now takes free ports from the operating system instead of fixed ports 29000-29737, so it no longer fails when another process holds one. ([cx-platform-connector#81](https://github.com/cx-home/cx-platform-connector/issues/81))
- The postgres page-write conformance case now expects the receipt postgres answers, `changes=0` for a plain INSERT, as the db spec states. ([cx-platform-connector#89](https://github.com/cx-home/cx-platform-connector/issues/89))
- The connector auth test for a revoked token no longer depends on wall-clock speed for its mint count. ([cx-platform-connector#93](https://github.com/cx-home/cx-platform-connector/issues/93))
- The connector pace test no longer fails on a loaded box by reading `paced=3` where it wants 2. ([cx-platform-connector#95](https://github.com/cx-home/cx-platform-connector/issues/95))
- The fabric placement test's 200-drains case now reads the daemon's memory growth over drains 201 to 400, after a 200-drain warm-up, and its nodes and callback listener no longer fail on a port taken under load. ([cx-platform-fabric#24](https://github.com/cx-home/cx-platform-fabric/issues/24))
- The fabric placement test's released-tenure case no longer fails on a loaded box: the sibling's first receive waits up to 30 s and the case asserts that it got an event. ([cx-platform-fabric#26](https://github.com/cx-home/cx-platform-fabric/issues/26))
- The fabric placement test's 200-drains case now names a missed drain by its index and line, and no longer fails when the test and its client are paused from outside for up to 80 s. ([cx-platform-fabric#27](https://github.com/cx-home/cx-platform-fabric/issues/27))
- The fabric test of a closed remote handle no longer fails on a busy box for lack of time, and a run that passes its time limit now reports that cause. ([cx-platform-fabric#34](https://github.com/cx-home/cx-platform-fabric/issues/34))
- The flow host's enqueue-guard case now starts a fixture that holds the host for 12 s, so the host no longer ends in the middle of the case once a wall-clock `[?sleep]` keeps the wall. ([cx-platform-flow#47](https://github.com/cx-home/cx-platform-flow/issues/47))
- The flow host's enqueue-guard case no longer depends on the speed of the box: its fixture's life is no longer one 12 s wall-clock hold. ([cx-platform-flow#48](https://github.com/cx-home/cx-platform-flow/issues/48))
- The store's fault-injection test for the wire client now waits for the session to attach before it arms a fault, so it no longer fails when the machine is loaded or paused. ([cx-platform-store#155](https://github.com/cx-home/cx-platform-store/issues/155))
- The columnar reclaim test no longer fails on a stale heap address left in a never-written slot of the test thread's own stack. ([cx-platform-store#156](https://github.com/cx-home/cx-platform-store/issues/156))
- The journal live-set test now holds its 64 B cap for each aggregate touched when it runs beside a compile. ([cx-platform-store#157](https://github.com/cx-home/cx-platform-store/issues/157))
- The store's log-device test now opens its file so that it reads the file's own device, not standard input's, and passes with standard input closed. ([cx-platform-store#159](https://github.com/cx-home/cx-platform-store/issues/159))
- The store's background-flush test now waits on the event each of its reads needs instead of a fixed time, and passes 20 of 20 runs under load. ([cx-platform-store#162](https://github.com/cx-home/cx-platform-store/issues/162))
- The store's `make test-v` now runs its columnar batch and its main batch whatever the other reads, and names the batch that failed. ([cx-platform-store#163](https://github.com/cx-home/cx-platform-store/issues/163))
- The store's flush-count test now counts a background checkpoint whose last file is covered by the next commit's full flush, so it no longer fails under load. ([cx-platform-store#166](https://github.com/cx-home/cx-platform-store/issues/166))
- The store's `make deps` and `make check` now take 916 s alone and 1,136 s inside a merge, where they took 112 min, with the same set of tests passing. ([cx-platform-store#178](https://github.com/cx-home/cx-platform-store/issues/178))
- The store test `store_sfilt_open_2037` no longer fails when it starts beside the long store tests; its wait now covers a filter rebuild that an earlier adopt left running. ([cx-platform-store#187](https://github.com/cx-home/cx-platform-store/issues/187))
- The store test `test_crash_at_every_byte_of_a_windowed_seal_151` no longer takes a background seal's listing for the explicit seal it cuts; no cut is skipped and no assert is loosened. ([cx-platform-store#193](https://github.com/cx-home/cx-platform-store/issues/193))
- Four store tests that failed under load, the gather test and the 40 ms peer beat test among them, now pass 10 of 10 under load, and the store's pre-merge run passes inside a merge. ([cx-platform-store#205](https://github.com/cx-home/cx-platform-store/issues/205))
- The reference storefront's drive step 53, "the fleet", no longer fails intermittently; `make test-oriel` passes 10 of 10 runs alone. ([cx-platform-xap#35](https://github.com/cx-home/cx-platform-xap/issues/35))
- The XAP surface-routes test now takes a free port from the kernel instead of a fixed one, and a "never bound" failure quotes the served program's output. ([cx-platform-xap#41](https://github.com/cx-home/cx-platform-xap/issues/41))
- The XAP serve-limits test's three-node case no longer reads another process's port when one of its extra ports is taken before the bind. ([cx-platform-xap#42](https://github.com/cx-home/cx-platform-xap/issues/42))
- The release cut checklist is complete: current release notes and changelog, every pin on its repository's main, and the growth rows of the walk and build tests read within their 2.2x bound. ([cx-private#2126](https://github.com/cx-home/cx-private/issues/2126))
- The release flow closes the gaps found preparing a cut from a clean clone: a dry run no longer hides a refusal the real tag would make, and a selection run that drops a step names it and fails. ([cx-private#2144](https://github.com/cx-home/cx-private/issues/2144))
- Under `--from-bump` the release flow now refuses to tag a commit that has no record of the whole test run on that sha. ([cx-private#2152](https://github.com/cx-home/cx-private/issues/2152))
- Fixed: the relay that copies coordination lines between the build machines no longer stops pushing while lines keep arriving; each line now arrives within one pass and control bytes are stripped. ([cx-private#2153](https://github.com/cx-home/cx-private/issues/2153))
- A pinned repository's own `make check` now runs against the merged `cx` before a merge, so a failing corpus in a pinned repository is named and refuses the merge instead of going unseen. ([cx-private#2154](https://github.com/cx-home/cx-private/issues/2154))
- The build runner on one machine now holds a run on low free memory or growing swap, not on the amount of swap in use, which idle processes kept high while memory was free. ([cx-private#2164](https://github.com/cx-home/cx-private/issues/2164))
- The merge check run now builds `cx` once instead of relinking it before every group of steps: about 18 s a group after the first, down from 646 to 830 s. ([cx-private#2165](https://github.com/cx-home/cx-private/issues/2165))
- Fixed: the timing runner on the measurement machine no longer lets a dead cell head its order and block every other timing start. ([cx-private#2171](https://github.com/cx-home/cx-private/issues/2171))
- Fixed: the timing runner's pause now also stops orphaned load loops left by a build, so a quiet timing run no longer measures beside them, and each timed run's log records the load it started at. ([cx-private#2172](https://github.com/cx-home/cx-private/issues/2172))
- Fixed: the agent scheduler no longer starts a second build of a piece that was already built and judged. ([cx-private#2173](https://github.com/cx-home/cx-private/issues/2173))
- Fixed: the agent scheduler no longer rewrites the timing queue's next entry against an order that names it, and every such write now has its own record line. ([cx-private#2174](https://github.com/cx-home/cx-private/issues/2174))
- Fixed: `v-pin-fresh` no longer reads a stale V compiler as fresh when a copied tree stamps the old binary newer than the new sources; such a tree's compiler is rebuilt. ([cx-private#2175](https://github.com/cx-home/cx-private/issues/2175))
- Fixed: two concurrent makes no longer relink `libcx-core.dylib` at once and fail on its install name; the second waits for the first and skips its own link. ([cx-private#2176](https://github.com/cx-home/cx-private/issues/2176))
- Fixed: two native-cache tests no longer fail under the whole suite's load; each now fills the cache with one `CX_NATIVE=sync` run, with its bounds unchanged. ([cx-private#2177](https://github.com/cx-home/cx-private/issues/2177))
- Fixed: `set_contains_cost_margin_test.v` now counts processor instructions instead of reading a clock, so it no longer fails on a busy machine; the whole suite passes, 334 of 334. ([cx-private#2179](https://github.com/cx-home/cx-private/issues/2179))
- Fixed: `deps_data_row_test.v` passes again; the core's cx-core-data pin now names a commit that has the two functions the core calls. ([cx-private#2180](https://github.com/cx-home/cx-private/issues/2180))
- Fixed: the six native-compilation test files that failed alone in the whole core suite pass again. ([cx-private#2181](https://github.com/cx-home/cx-private/issues/2181))
- Every V test file of the connector now runs on a merge step or is listed as excluded with its issue: 24 of 27 run, and a check fails on a file in neither list. ([cx-private#2182](https://github.com/cx-home/cx-private/issues/2182))
- Fixed: the test cases of `stdlib/io.cxd` no longer leave temporary entries behind on each run; their pile-up had made the pre-merge check of cx-binding-v take 417 to 1,616 s on one tree. ([cx-private#2183](https://github.com/cx-home/cx-private/issues/2183))
- Fixed: the Makefile no longer runs `git worktree list` on every expansion of one variable; `reader-parity` in a merge preparation takes 69 s again, down from over 11 minutes. ([cx-private#2185](https://github.com/cx-home/cx-private/issues/2185))
- Fixed: two agent-scheduler rules that matched the core keeper by name now also match its dated name. ([cx-private#2186](https://github.com/cx-home/cx-private/issues/2186))
- Fixed: `const_lazy_read_test.v` now runs with an empty `HOME`, so a warm cache no longer hides what it measures, and `env_retention_test.v` passes again. ([cx-private#2187](https://github.com/cx-home/cx-private/issues/2187))
- Fixed: `native_only_test.v`, `row_build_count_455_test.v` and `deps_data_row_test.v` pass again, and the whole core suite reads 334 of 334. ([cx-private#2188](https://github.com/cx-home/cx-private/issues/2188))
- Fixed: a merge whose selection means the whole suite no longer drops `test-vcx-suite` and runs none of the core's test files; a dropped suite step now fails the merge. ([cx-private#2189](https://github.com/cx-home/cx-private/issues/2189))
- The JSON conversion memory row of `perf-pair` now reads five document sizes instead of one, so a moved collection no longer shifts it by 17 % and refuses a change that uses no more memory. ([cx-private#2190](https://github.com/cx-home/cx-private/issues/2190))
- The `par_map_k8` CPU ratio row of `perf-pair` no longer fails when a single worker gets faster, and its limit is the same on every merge tree. ([cx-private#2191](https://github.com/cx-home/cx-private/issues/2191))
- The collector's one-thread cost test no longer fails under load from one early expensive reading; its last-quarter bar reads over a settled state, 0 failures in 570 loaded runs. ([v#116](https://github.com/cx-home/v/issues/116))
- Fixed: `vgc_oversized_regrow_test` no longer fails about one run in four on a stale stack word that kept a dropped buffer marked; 120 of 120 runs pass, and the collector itself is unchanged. ([v#137](https://github.com/cx-home/v/issues/137))
- No change: the one run of `store_group_compact_test` that applied 99,992 of 100,000 appends did not repeat; the test passes 10 of 10 beside the whole store test run at 4 parallel runs. ([cx-platform-store#202](https://github.com/cx-home/cx-platform-store/issues/202))

### Earlier in this release (to 2026-09-24)

### Added

- **`attempts=` on a flow `[step]` — a bounded re-attempt of a FAILED act,
  gated on the command's own `[idempotent]` declaration (#1314; RULED:
  789-WF-26a).** §2.3's word table has carried `attempts=` since vocabulary
  round 2 while `validate` refused it as unimplemented, so the only spelling
  for a flaky external act was "make it idempotent and re-run the courier".
  A step may now carry `attempts=N`: a failed act with the bound unspent
  records `:retrying attempt=K` and is re-offered, and the failure path opens
  only on exhaustion, where a second `:failed` transition carries
  `reason=:attempts-exhausted` so the record distinguishes "the act failed"
  from "the act failed N times". `attempt=K` rides the step row and
  `:retrying` joins §2.2's closed status set. **The gate is the command's,
  not the flow's:** `validate` admits `attempts=` only where the resolved
  resolver row says `idempotent=true`, and refuses `CXER4952` NAMING THE
  VERB otherwise — absence is a negative disposition (RULED: 789-WF-38a),
  deny-by-default, because an ungated re-attempt would let a document
  authorize a double charge. The test reads the row's VALUE rather than its
  existence, which is what lets a dry run's `idempotent='unresolved:'`
  sentinel stand the gate down instead of inheriting a fabricated `true`.
  The WAIT between attempts landed with it (RULED: 1314-c1 .. c4): `every=`
  is a durable timer named `<run id>:<step>:wait`, armed `on-missed
  :coalesce`. A flow timer's name gained a KIND segment to make that
  possible — `sched` treats a name as the registry identity, so one name for
  a step's `deadline`, its re-attempt `wait` and its W3 rung meant the
  second timer armed silently DELETED the first. A step with `attempts=` and
  no `every=` re-offers on the next drive, which is WF-26's own stated
  default. Not landed: the `retry-after=` FLOOR under the cadence — an
  ABSOLUTE `retry-after=` is taken relative to `now` and the runner law is
  pure, so the instant has to reach it on the event; that letter is on
  #1314 and no producer in this release emits the absolute form.

- **One `[$ux:form]` reaches BOTH of cx's declaration systems (#1217; RULED:
  1217-VF-1).** cx declares commands two ways — a `[?def]` with an `[effects]`
  clause, and a XAP feature grammar's `[verb …]` over the `[noun …]` it
  `[writes]` — and the UX projection reached only the first. `cx xap init`
  scaffolds the second, so an adopter who followed cx's own scaffold end to end
  handed `[$ux:form]` a correct verb name from a correct contract and got
  `ux-no-such-command`, which reads as a typo. The capability was not missing;
  it was a SECOND public entry, `ux:feature-form` (#787 W5), that nothing
  pointed at — two entries for one projection, forcing every caller to know
  which declaration system produced its verb before it could pick one.
  `[$ux:form SOURCE VERB OPTS]` now dispatches on what the source IS: a string
  is module source text and takes P0-17's path unchanged; a `[feature …]` or a
  composed `[grammar …]` element takes the grammar path, resolving a qualified
  verb through the composition; and a string that carries a feature *document*
  rather than module source — what `[$io:read-file]` hands over, which is this
  issue's own reproduction — takes the grammar path too, because a `[?def]`
  module never parses to a top-level `[feature]`/`[grammar]` element, so the
  test is definite and it runs only where the def lookup was about to refuse. `ux:feature-form` is retired cutover-first with
  no alias (twelve call sites in-tree; cx has no external users). Its refusals
  are told apart as values — `ux-no-such-command`, `ux-not-a-command` (the def
  exists and declares no `[effects]`, previously indistinguishable from a
  typo), `ux-no-such-verb`, `ux-verb-observe`, `ux-source-unreadable` (which
  had been leaking `CXER0100 cx:ast: SOURCE must be a string`, naming an
  internal helper the caller never called). `ux-verb-observe` is a behaviour
  fix and not only a diagnostic: an `observe` verb projected a form with a
  SUBMIT BUTTON and no inputs, offering a write on a verb that declares it
  reads. New normative claim **P0-129**; pinned by
  `ux-122-one-entry-projects-both-declaration-systems` and
  `ux-123-form-tells-its-refusals-apart`.

- **`cx-stdlib/flow` §3 says which of its verbs answer, and a gate holds it
  (#1327; RULED: 1327-a).** §3 declared seventeen public verbs while the
  module registered six, and nothing was red: `flow-vocabulary-gate` reads
  §2.3's word table and never looked at §3, and `check-code-spec-consistency`
  compares signatures for defs that exist — a def that does not exist has no
  signature to compare. So a caller reading §3 could not tell a verb that
  answers from one that names a wave. §3 now carries a per-verb status table
  using the marking §4.24 already uses for a binding kind (RULED: WF-36):
  `shipped`, or `named landing` citing the section or ruling that owns the
  verb and saying "not yet implemented". The gate gains check D, which holds
  the table against the module in BOTH directions — including the drift
  nobody had looked for, `fold-record`, `scope=public` and shipped in W1 and
  never declared by §3 at all. Six mutations were run against the new check
  and each goes red with exactly one finding.

- **The playground gate grades the ANSWER, not just the run (#1170 §C1; RULED:
  1170-a).** `make verify-playground-examples` replayed all 182 examples through
  native `cx` and failed only on a non-zero exit or an unterminated note
  comment — it recorded no answer and compared none, because the corpus held
  none. So a semantics change retired an example's MEANING while the gate
  stayed green: R-A1 (2026-08-25) made a bare `[name …]` head data
  construction rather than a builtin call, and FOURTEEN examples stopped
  computing what their note claims while still exiting 0. `[concat "hello" ", "
  "world"]` echoed `[concat 'hello', ', ', 'world']` under a note promising
  `'hello, world'`, for three release windows, and #1033's wasm sweep could not
  see it either — it compares wasm against native for the same source and both
  agree on the wrong answer. The generator now records every audited answer in
  `scripts/gen_guide/playground/examples.out.cxd` — `[out-text [# … #]]`, the
  same element the conformance corpus uses for a pinned program answer — and
  `--check` compares it, so a changed answer is a diff a human must accept
  instead of a silence. The pin is a SEPARATE generated file, never spliced
  into the hand-authored corpus (a generator that rewrites its own
  hand-authored input is how `design/787/tools/gen_ux_fixtures.cx` came to
  delete seven fixtures); the two claims — "the bundle is stale" and "an
  example computes something else" — are reported separately, because they
  need different fixes.

- **Two corpus LINTS, so neither defect class can come back one example at a
  time (#1170 §C2 + §C3; RULED: 1170-b, 1170-c).** §C1's pin makes a retired
  construct visible in review; these make it visible to the machine, and both
  run BEFORE anything is written, so a corpus that trips one cannot be
  regenerated past — the fix is by hand in `examples.cxd`, which is the point.
  **§C2, the bare-builtin-head lint,** asks the ENGINE which bare heads name
  builtins rather than carrying a list: `[$NAME]` answers `user-undefined` for
  a name that is not callable and an ARITY error for one that is, so there is
  no second copy of `builtin_dispatchable` to go stale (the generator's own
  30-name `BUILTIN-NAMES` constant, kept for tag inference, is already wrong —
  it carries `modulo` and `rem`, which are not callable at all). The name alone
  over-reports: `and`/`or`/`not` are bare-spelled operators, `cast` is
  dispatched bare WITH arguments, and `log`/`name` are data elements that
  happen to share a builtin's name — so the second condition is §C1's pin, and
  an entry is flagged only when the construct CAME TO REST in the recorded
  answer. What survives is a genuine data element named after a builtin, and
  `[bare-builtin-ok [# reason #]]` states that per entry, graded in BOTH
  directions like the wasm marker so the corpus cannot be defeated by marking
  it wholesale. **§C3, the `[?let]`-cascade lint,** refuses a `[?let]` whose
  DIRECT child is another `[?let]` — the inner one is then in the outer's body
  position, which is the only place a second binding list can go, and `[?let]`
  takes all its bindings in ONE flat list where each reads the ones before it
  (`code.md` §8.5). Sixteen of 202 entries cascaded, `172` six deep, and
  `17-let-nested` taught it; the last three — the sequence-diagram examples
  `162`/`171`/`172`, left standing by §C1 because `make test-playground-mermaid`
  grades the emitter's shape classification — are flattened here under a green
  run of that gate, so the lint lands with **no allow-list at all**. It needs
  none, and that is the part worth keeping: the rule is structural and asked of
  `cx --ast`, so the `[?let]`s nested inside an `[?async]` or `[?worker]` body
  (`84`, `85`, `87`, `90`) pass without any directive being named anywhere, and
  a rule with no name list cannot go stale when a fifth scoping directive is
  added. Both lints report and neither exits; one gate exits after both, because
  "fix one, rerun, discover the other" is the pain that teaches people to ignore
  a gate.

- **A feature name is ONE segment; `/` is the qualification separator and is
  therefore taken (#1191; RULED: 1191-a).** `feature.cxs` accepted any string
  as a feature name, so a feature named `pb/store` validated, composed and
  qualified its members correctly — `pb/store/make`, `pb/store/r` — and then
  refused EVERY ordering rule in itself at W4, whichever way the target was
  written, because the rule-target scope check read the head of the FIRST
  slash as the owner. A feature with no ordering rules worked perfectly with
  a slashed name; add one rule months later and the refusal named the rule,
  not the naming choice made at the start, and the fix was to rename the
  feature and with it every verb and noun it qualifies. `/` now refuses in
  two places: by `[pattern]` in `feature.cxs`, so `cx validate` names it at
  authoring time, and as a `:w1` conflict at compose, so a `[feature]` value
  built by hand cannot smuggle one in. The refusal names the convention —
  publisher qualification uses `.`, `acme.store`, which nothing in the
  composition algebra splits on — so the fix is learnable from the
  diagnostic. Verb and noun names carry the same pattern: a qualified name is
  `<feature>/<member>` and `a/b/c` cannot be split without already knowing
  the feature set, which is a property the composed grammar's readers cannot
  be asked to have. Specified in §2 and in §4's W1 row (now **feature-name
  validity**); fixtured both ways (`xap-compose-126` refuses the slashed
  feature naming the separator, `xap-compose-127` composes the SAME feature
  and its ordering rule green under the dotted name).

- **A key with one registration is now REPORTED, and it is a note like every
  other observation (#1190; RULED: 1190-a, 1190-b).** Keys are the shared
  rulers owned by no feature, and W2 checks exactly one property of them —
  that every registration onto a name agrees in value type. Nothing checked
  that the NAME was the one the author meant, so `order-id` and `order_id`
  composed green as two rulers: the join the author intended did not exist and
  the first evidence was an empty readout at runtime, which is the class the
  W-gate exists to eliminate. `[$xap:compose-report]` now carries
  `[note code=':solitary-key' at='<feature>/<noun>#<via>' key='<key name>'
  detail=…]` for each such key — `at=` locates the one registration, `key=`
  names the ruler. It is a REPORT, not a gate: `ok=` is untouched and
  `compose` still raises on conflicts alone, because there is no declared key
  vocabulary to judge a solitary key against and a private field wearing a
  global name is a legitimate, if unwise, choice. Counting registrations
  catches the TYPO class exactly and says nothing about two features meaning
  different things by one correctly-spelled name; only a key vocabulary can,
  and that is #1199. The report rides the existing notes channel rather than
  an element of its own: `xap_grammar_composition.md` §8.1 gives a report two
  answers — a `[conflict]` moves `ok=`, a `[note]` does not — so an
  observation about a grammar that composed is always a note, and a parallel
  element would have made "does this move `ok=`?" un-answerable from the
  element name. Specified as §4.13; fixtured both ways (`xap-compose-068`
  reports both keys of the one-character-apart pair, `xap-compose-069`
  reports nothing when the key actually joins).

- **A grammar's own laws no longer follow their caller — the grammar-expression
  environment (RULED: GE-0..GE-3,
  ledger/rulings_2026_09_05_grammar_expression_env.md).** A rule's `[check]`
  (§4.9a) and a derived noun's `[fold]` (§4.12) evaluated in the `cx:eval`
  sandbox, which installs THE CALLER's `[?lib]` set as a non-widening
  allow-list. That is right for `cx:eval`, where the caller is the author of
  the fragment, and wrong for a grammar, where the author is the FEATURE and
  the caller is whoever emitted the intent. Measured on the shipped tree: the
  same feature, the same law, **admitted or refused depending on whether the
  emitting program happened to `[?lib] 'cx-stdlib/strings'`** — and it failed
  in the loud direction, refusing every intent, which reads as "checks are
  broken". §4.9's whole claim is that a module and a grammar rule refuse the
  same intent for the same reason; a law whose meaning follows its caller does
  not meet it.

  The environment is now **fixed by the grammar** (new §4.9b): the expression's
  own bindings, the built-in operators, and exactly `cx-stdlib/strings`,
  `cx-stdlib/math` and `cx-stdlib/re`, pre-imported under their canonical
  prefixes with no import line to write. One definition covers `[check]` and
  `[fold]` alike — they share the code path, and describing it twice is how
  they would drift. A call to any other module is a **compose** conflict (W10 /
  W13), so the author meets it when the grammar is gated rather than the
  adopter once per intent; `CXER4113` is unreachable from a grammar expression.

  **Why these three, and how the list grows.** Every member declares no impure
  def — a property #1298 made VERIFIED rather than trusted, since the module
  loader now runs the purity checker over each module's defs and its resolved
  imports. Purity is necessary and not sufficient: `zip` and `tar` are pure and
  would put decompression on a commit path, `diagram` is pure and has 559
  members, and the protocol vocabularies have no business in a law about a
  record's values. A module joins the list **by ruling, with the case that
  motivated it** — never because it happens to be pure. Nothing is
  HTTPS-resolved and nothing is author-named, so a law carries no supply chain;
  `re` is RE2, so matching stays linear-time in a path that runs once per
  intent.

  **Adopters.** A `[check]` or `[fold]` that today calls a module and happens to
  work — because the calling program imported it — becomes a compose refusal.
  Nothing in this tree did (the landed fixtures are builtins-only), but it is a
  real cutover and it is the point: a law that worked by coincidence was not
  working. What newly becomes possible is the larger half — textual laws are
  expressible **on the component path**, which has no module `apply` to fall
  back on.

  Ruled in the same pass and NOT built (RULED: DF-1/DF-2,
  ledger/rulings_2026_09_05_computed_fields.md): the grammar does not COMPUTE
  field values. A value is supplied by the caller and checked by the grammar. A
  URL-safe slug needs no new surface — it is a pattern-typed field plus
  `identity=`, computed once at creation by the caller precisely because an
  identity must be stable.

- **A derived noun carries its own `[fold]` — wave D of the constraint grammar
  (#1305; RULED: 1308-CG-5,
  ledger/rulings_2026_09_05_constraint_grammar_1308.md).** §4.2 made a derived
  noun deriver-reserved: computed by a component bound in the wiring. That is
  right when the derivation is a program and wrong when it is a QUERY — and a
  readout is almost always a query. A composed XAP could not have a readout
  family without shipping a component per readout (behavior travelling as
  code), and the `[$xap:component]` path could not run it even then. A
  `derived=true` noun may now carry the derivation itself, as a planar
  comprehension over its own `[from …]` sources:

  ```
  [noun name=by-region derived=true
    [field name=region type=text] [field name=orders type=int]
    [from 'orders/order']
    [fold "[?for [in $o 'orders/order'] [group-by $o/region]
            [yield [by-region region=$key orders=[$count $group]]]]"]]
  ```

  `[?for]` stays THE comprehension — no query surface is added. **W13** holds
  the comprehension's generator sources to the noun's `[from …]` set
  (provenance is the read-authority envelope), holds it PURE (a fold is
  recomputed on read, so an effect inside it would run on every read), holds
  every `[yield]` to the noun's own name carrying only its declared fields, and
  refuses a `[fold]` on a noun that is not `derived=true`. Run assembly stops
  raising **`CXER4875`** for a folded noun — it has a producer, and the
  producer is the declaration — and the slice is **recomputed from its
  sources' current slices on read**, deterministically. A `[deriver]` bound in
  the wiring still overrides the fold: one noun, one producer, and the wiring
  has the last word.

  Additive: a derived noun without a `[fold]` keeps `CXER4875` exactly as §4.2
  states it, and nothing about `[from …]`, W5 or W7 changes.

  Landing this closes the #1308 campaign (waves A–D). The planar layer gains
  two static-extraction surfaces it was already specified to have —
  `planar_comprehension_shape` (a comprehension's literal sources and yield
  shapes) and `planar_bind_literal_sources` (rewriting a host-resolved literal
  source into a binding) — both structural, both usable by any host that
  resolves names rather than values.

- **The bitemporal read — `[$xap:state RT PATH {at-seq: N, valid-at: T}]` —
  wave C of the constraint grammar (#1306; RULED: 1308-CG-6,
  ledger/rulings_2026_09_05_constraint_grammar_1308.md).** Wave A gave the
  valid-time axis one spelling (`[field … axis=valid-from|valid-to]`); this is
  the read that uses it, in `core/bitemporal.md`'s own names. `at-seq: N` folds
  the slice to a journal point (a compaction summary has no seq of its own and
  is kept at every N — a read never sees less than what compaction already made
  permanent). `valid-at: T` keeps the records whose half-open `[from, to)`
  contains `T`, with an ABSENT `valid-to` as the open end, reading the axis
  field NAMES off the attached grammar so a noun that declares no axis is
  filtered by nothing rather than guessed at. Given together the two axes
  INTERSECT, which is the bitemporal question itself: what did we believe at
  journal point N about what was true at T. **`as-of` is not minted** — L118
  names this read `{at-seq, valid-at}`, and one spelling for one thing is why
  the axis is in the grammar rather than in each vocabulary.

  Filed out of this wave, with a corrected premise: **#1310** — the xap fold
  does not consume the journal's `[supersedes]` correction taxonomy, so a
  corrected record still shows in the xap read while the journal read has
  already dropped it. The CG-6 ruling deferred that fold on the ground that
  the taxonomy was "unshipped in `stdlib_journal.v`"; it had in fact shipped
  at 3b7ae5b01, and the real remaining work is the XAP fold's, not stream 8's.
  The ruling's outcome stands; its stated reason did not survive contact.

- **The grammar's laws are EVALUATED — wave B of the constraint grammar
  (#1302, #1301, #1304; RULED: 1308-CG-2 / CG-1 / CG-4,
  ledger/rulings_2026_09_05_constraint_grammar_1308.md).** A `[rule]` carried
  a prose `[statement]` and nothing evaluated it: every law a downstream
  vocabulary claimed was enforced by a module's `apply` under `[$xap:host]` or
  by nobody, and a `[$xap:component]` runtime held no law at all. Three
  declarations now run at the ONE pre-commit enforcement point §4.9 opened —
  after the PEP admits, before anything is appended, the position `apply`
  occupies under the host — so a module and a grammar rule refuse the same
  intent at the same moment, and **nothing is appended** on a refusal:
  - **`[check 'SOURCE']`** (§4.9a) — the law itself, as a PURE cx predicate
    over `$intent`, `$row` (the identity's merged record, absent when the
    identity is new) and, at `scope=fold`, `$slice`. Purity is checked at
    compose by the shipped checker (**W10**), which is what lets the runtime
    evaluate it WITHOUT the `eval` capability: that capability gates running
    arbitrary data as code, and a predicate the gate has proved pure is not
    that. A false answer refuses **`cx-err:CXER4865` E_XAP_RULE_REFUSED**
    naming the rule and carrying its `[statement]`; an `[err]` answer refuses
    the same way with the cause, because a law that cannot decide has not
    admitted anything. `nouns=` is required beside a `[check]`. The predicate
    is source text — the treatment a `[?def]` body already gets — because an
    unquoted expression is CONTENT in a document and is EVALUATED on the spot
    in a program literal; a quoted body is the one spelling that means the
    same thing in both positions.
  - **`kind=cardinality`** (§4.10) — the enum member that had been in the
    rule-kind vocabulary since it was written, read by nothing. `of=` names
    the group of sibling-noun-typed alternatives, `min=`/`max=` bound how many
    one record may fill (**W9**), a second alternative refuses
    **`cx-err:CXER4866` E_XAP_CARDINALITY** naming what is present, and a
    `[facet]` over the GROUP is admitted where §4.5's "never a sub-noun" arm
    refuses it — a group has values to count, namely the alternatives' names.
  - **`[transition field= from= to=]`** on an act verb (§4.11) — the state
    machine every vocabulary hand-rolls. **W12** holds the field to an
    enum-typed field of a noun the verb `[writes]` and every state to a member
    of that enum; ordering between two transitioning verbs is DERIVED and a
    hand-written `kind=ordering` rule contradicting it is a W4 conflict; a
    state with no outgoing transition is a compose-report
    `[note code=:terminal-state]` with `ok=true`. At the point, a record whose
    state is not in `from` refuses **`cx-err:CXER4868` E_XAP_TRANSITION**
    naming actual and allowed; a NEW identity admits only the enum's initial
    (first-declared) state; and the runtime **writes `to`** onto the committed
    record, so an intent carrying a different value for that field is refused
    rather than silently overwritten.

  **Adopters.** Additive throughout except the cardinality rule: a
  `kind=cardinality` without `of=`/`min=`/`max=` no longer composes green, and
  the only such rule in the tree was #1301's own probe. A prose-only rule stays
  runtime-class documentation exactly as §4 says — declaring is what buys the
  enforcement, and a contract sealed under a prose law becomes enforced only
  when it declares one, which is a re-publish under SEA-1. One behavior change
  worth naming: with a grammar attached and no component claiming a verb, the
  fold now routes by the verb's written NOUN (`/<noun>`) instead of falling
  back to an arbitrary bound component's bind — a rule that reads a row and a
  fold that writes one have to agree about where the row is.

- **The feature grammar carries its nouns' FIELDS, their TYPES, and the
  valid-time axis — wave A of the constraint grammar (#1307, #1303, #1193,
  #1306; RULED: 1308-CG-7 / CG-3 / CG-6,
  ledger/rulings_2026_09_05_constraint_grammar_1308.md).** The composed
  grammar named the nouns and carried nothing of what they hold, so a served
  grammar was not sufficient for a surface and every client re-read the
  feature documents the grammar was the projection of. Three declarations
  close that, and one of them closes a silent hole beside it:
  - **Fields on the composed grammar** (§4.8): a `[noun]` entry now carries
    its `[field]`s verbatim and in declaration order, its feature's
    `[types]`, `identity=` (which DEFAULTS to the field the feature's sole
    key registration names on that noun) and `known-by=` (the one field a
    surface shows when it can show one), beside the `[views]` it already
    carried. An `observe` verb may declare `answers=law` — the readout a
    governance surface offers without hard-coding a verb name (at most one
    per feature). **W15** refuses an `identity=`/`known-by=` naming no
    field, a second `answers=law`, and `answers=law` on a non-observe verb.
    An identity that cannot default because two registrations name the noun
    is a compose-report **`[note code=:identity-ambiguous]`** — a report, not
    a violation: `ok=` is untouched.
  - **`type=` resolves** (§4.6): a field's type is a member of the closed
    grammar scalar set (`text`, `prose`, `int`, `decimal`, `bool`, `instant`,
    `interval`, `geo-point`, `ref`), a SIBLING noun, or a name declared in
    the feature's new `[types]` element — which holds `core/schema.md` type
    declarations verbatim (`[type money::decimal [min 0] [unit currency]]`).
    Anything else is **W11**. At the one pre-commit enforcement point (§4.9 —
    after the PEP admits, before anything is appended, the position a
    module's `apply` occupies under `[$xap:host]`) an intent field whose
    value the declared type does not admit refuses **`cx-err:CXER4867`
    E_XAP_FIELD_TYPE** naming field, type and value, with nothing appended.
    A `[$xap:component]` runtime holds this law too — it held none before.
  - **The valid-time axis** (§4.7): `[field … axis=valid-from|valid-to]`
    gives `core/bitemporal.md` L115's half-open interval ONE spelling instead
    of one per vocabulary. **W14** refuses a non-`instant` axis field, two
    fields on one axis value, and half a pair.

  **Adopters.** Additive for every sealed contract *except* `type=`, which was
  free text and is now closed: a feature whose fields all resolve composes to
  the same grammar plus its fields, and a `type=` outside the three
  resolutions no longer composes green. The cutover is one pass, no
  dual-accept — the tree's own domain quantities (`did`, `hash`, `money`,
  `mmsi`, `knots`, `deg`, `nm`, `minutes`) are now declared `[types]`, and
  `string`/`duration` are spelled `text`/`interval`. `label=` is NOT the
  field-naming attribute: it stays the display name §4.3's `[rename]` writes.
  The field a surface shows when it can show only one is **`known-by=`** — a
  spelling no reader can mistake for a display string, and one that pairs with
  `identity=` so the two teach the difference they turn on: the system
  ADDRESSES a record by its `identity`, a person RECOGNIZES it by its
  `known-by`.

- **The noun-level `[views]` declaration — sort, facet, default order and
  hidden-by-default as compose-checked CLAUSES, never verbs (#1285, RULED:
  VG-1; ledger/rulings_2026_09_04_view_grammar.md).** Sorting, filtering,
  faceting and paging have no effect and commit nothing; they are the
  comprehension's clauses (`[where]` / `[order-by]` / `[group-by]` /
  `[yield]`) applied to a noun, the third part of speech beside verb and
  noun. A noun may now declare what those clauses may do over it:
  `[views [sort field=…] [facet field=…] [default-order field=… dir=…]
  [hidden field=…]]` (xap_grammar_composition.md §4.5, feature.cxs). The
  compose gate gains **W8** (unknown field, default order not sortable,
  facet over a sub-noun, a field twice in one role — every arm reported);
  the composed grammar carries `[views]` verbatim; `[$xap:instantiate]`
  accepts `[add on=NOUN [views …]]`. `cx-x/ux` consumes it: `[$ux:table]`
  omits `[hidden]` fields unless the `order` hint names them, and
  `sort-of` / `facet-of` / `ordered-by` / `sort-fields` / `facet-fields` /
  `hidden-fields` derive the P0-60/61/62 controls from the declaration.
  **Adopter note — additive.** A noun with no `[views]` composes and
  renders exactly as before. A feature that pages or sorts a noun declares
  `[views]` on it; the gate names the noun and field when a declaration is
  wrong. A feature that implemented sort or filter as INTENTS migrates them
  to queries (cutover-first, no dual-accept): an effectful "sort" verb was
  never a verb. `show=disabled` stays authorization; `[hidden]` and the
  `view`/`order` hints are presentation; the two never share a word.

- **Durable view preferences and saved views are journal streams (#1286,
  RULED: VG-2a; ux.md §11.6 P0-131–P0-136).** The sort, narrowing, page and
  column choice of *this page* stay in the URL. A viewer's own defaults live
  in `prefs:<principal>` and a shared named view in `view:<entity>` — the
  stream of the owning aggregate (P0-100). `ux:set-pref` / `ux:clear-pref`
  and `ux:save-view` / `ux:drop-view` (the `ux:save-view` claim) are
  ordinary commands: `[$ux:pref-entry]` / `[$ux:view-entry]` gate them and
  build the entry the caller appends, actor-stamped. The stream key is the
  server's: a `principal=` / `entity=` / `scope=` / `stream=` / `visitor=` /
  `session=` in the payload is refused `ux-view-scope-supplied`, a
  preference at the anonymous floor `ux-pref-unattributed` (P0-75), and a
  pref or view names only what the noun's `[views]` declares
  (`ux-view-undeclared`, VG-1). `[$ux:prefs]` / `[$ux:pref-for]` /
  `[$ux:saved-views]` fold the streams; `[$ux:view-params pref url]` lays the
  URL over the preference (a key the URL carries wins; `sort` and `dir`
  travel together); `[$ux:view-noun]` / `[$ux:view-rows]` read a saved view
  as the derived noun it is. **Adopter note — additive.** A feature that kept
  "remember my sort" in a session field or in the client moves it to a
  `prefs:` stream through these commands; nothing else changes.

- **`cx-stdlib/saml` — the SAML 2.0 service-provider verify core (#1091,
  RULED: S-0…S-9).** `verify` takes the raw XML octets and the IdP's public
  keys and returns **the verified subtree** — never a boolean beside a
  document — so no caller can hold a "valid" answer and read a different
  node, which is what every signature-wrapping variant exploits;
  `assertion` checks the `Response` envelope and selects the one covered
  `Assertion`; `validate` checks `Issuer`, `Conditions` and bearer
  `SubjectConfirmation` against `opts.now`; `attributes` / `name-id` read
  every text node with comments elided, which defeats the comment-
  truncation class. The module reads XML itself (the core importer is
  data-oriented and not infoset-faithful), canonicalizes exclusively,
  refuses SHA-1 and every transform beyond enveloped-signature + exclusive
  C14N, never consults `KeyInfo`, holds no state and reads no clock.
  `CXER5400–5411`. The 81-case corpus (every XSW family, transform abuse,
  well-formedness, each code) was written before the verifier and its
  canonical octets are pinned against libxml2, not against the module.

- **A perf ratchet in the release cut (#1249, RULED: 1249-Q1a).**
  `make perf-ratchet` measures (`bench-json`, now including gate 15's
  `[?for]`/`[?map]` MB/s) and compares against the committed
  `bench/baseline.json` at 10 %; `tag_release.sh` aborts the cut on a
  regression and re-pins the baseline on green (release-process.md §2,
  phase 1b).

- **Closed-key maps: the schema `[keys CLAUSE…]` constraint wrapper
  (#1155, RULED: EN-2).** A `[map K V]` declaration closes its VALUE
  domain through `V`; `[keys …]` applies the same `§7` catalog to its
  **KEY** domain — `[type optable::[map string int] [keys [enum plus
  minus times]]]`. Wrapped clauses fire their own codes against the key
  (`S007` enum, `S008` pattern, `S006` range, `S018` len) with the key
  locus in the message, so the wrapper mints nothing for the domain
  tests. `[req]` beside a `[keys]`-level `[enum]` makes the key set
  **total** — every declared member must be present — and the one new
  validation code, **`S021`**, names the absent members; without it the
  set is subset-closed. This is the answer to the enum-keyed table the
  `EnumMap` / TS-`Record` lineages expect: **close the key SET, do not
  mint a key kind**, so closed-key tables arrive over the existing seven
  key kinds (`cxdm.md` §2.6), travel with the schema, and carry §16.5
  evolution. `cx schema export` projects the closure onto JSON Schema
  `propertyNames` / `required`, and refuses loudly — naming the clause —
  for `[keys [range …]]`, which has no faithful image (a JSON property
  name is a string). `cx schema infer` never emits `[keys]`: closure is
  an authored claim, not a corpus observation.
- **`[enum …]` payload hygiene, `S022` (RULED: EN-2 P16).** A duplicate
  member and an empty member list — in value position or inside
  `[keys]` — are schema-load errors. Both are authoring slips with no
  meaning to preserve; an empty `[enum]` is a refusal written as a
  constraint.

### Changed

- **Evaluator hot paths (perf):** map key lookup compares keys without
  formatting them, and `[$map:get]` / `[$map:contains]` walk the carrier
  directly — int-keyed probes 3.5×, string-keyed 2.6× (#1240; the wide-map
  hash index is an open owner question, 1240-Q1); parameter defaults are
  parsed once at `[?def]` (#1243); `+ - *` classify their operands in one
  pass (#1244); call envs alias the dynamic context instead of cloning it
  per call under `[?with-scope]` (#1245); string-carried scalar images
  (atoms always; short dates / decimals / bigints / bytes / durations /
  periods) are interned per parse (#1247). All byte-identical.
- **The CX, XML and Markdown emitters write into one `strings.Builder`
  (#1242 B).** The per-level `[]string` + `join` accumulators are gone;
  byte-identical across 3,448 in-tree pairs and the extraction gate. The
  deep-nesting shape was quadratic in joins: on a 90-deep 4.5 MB corpus
  `--to=cx` is −30 % wall and −50 % peak RSS, `--to=md` −28 % / −49 %;
  the flat 20 MB corpus (parse-bound) drops ~7 % peak. Plain `cx fmt`
  does not ride these emitters — its own outlier is #1281.
- **`bench/repr` re-pinned to measured +5 %** (json 7.95, xml 8.35, cx
  8.00, new `cxel` lane 16.30): the `+1.0` headroom for a retained input
  copy is gone with #1208 — the `-prod` and `-O2` drivers now agree
  byte-for-byte.

- **The feature runtime contract takes the deployment context `$host`, not a
  bare store handle (#1210, RULED: HC-1 —
  `ledger/rulings_2026_09_04_host_context_1210.md`).** A feature used to
  receive a store handle and a clock tick and NOTHING naming the deployment:
  not the tenant, not the journal its cascade commits to. Both were known to
  the host and kept there, so a feature that owned its fold had to open a
  journal from an environment variable and re-state the tenant with nothing
  checking agreement. The §1.2 entry points now take ONE deployment-context
  element in the position the store handle held — `readout ($host $t)` ·
  `readout ($host $t $actor)` · `apply ($verb $intent $host)` ·
  `simulate ($host $t $params)` — where
  `[host tenant='acme' [store <handle>] [journal <handle> stream='acts']]`:
  `tenant=` is the deployment's tenant NAMED in the value, `[store …]` is the
  same capability-scoped handle as before (`[$first $host/store]`), and
  `[journal …]` is the deployment's bound act chain — the journal handle the
  runtime itself commits through, so a feature folds the tenant's own chain
  (`$journal:fold` / `since` / `head`) and appends to it, re-opening nothing.
  The journal child is ABSENT when the deployment declares no
  `[runtime [journal …]]` binding (guard with `[$present $host/journal]`),
  and absent with a loud boot notice when that binding is a served `xsp://`
  fabric, whose chain lives in the daemon. Arity is untouched (the 2/3-param
  readout lens still selects by arity) and the context grows by a child, so
  the next deployment resource costs no signature change. **Cutover-first, no
  dual-accept:** the argument's KIND changed, and no static check can catch a
  module built against the old contract (same arity, parameter names are
  irrelevant) — it receives an element where it expects a store handle and
  fails at its first store call. Feature packages published against toolchain
  0.17.0 or earlier must be republished for this contract; a package's
  `compatibility` floor is what declares the toolchain it validates against.
- **XAP deployment host: `POST /intent` takes the ACT, and journals it whole
  (#1260, RULED: CA-1/CA-4 — `ledger/rulings_2026_09_03_canonical_act_form_1260.md`).**
  There is one act form at every boundary: `[do 'ns/verb' [field value]…]`,
  the form the in-process `emit` and the web bridge already journal. The
  host's body is now that act, bare or inside the wire envelope `[event
  actor=? focus=? [do …]]` (envelope facts, never fields); the host resolves
  the head through ρ (focus from the envelope), appends the qualified act
  WITH its fields, and hands a feature's contract `apply` the committed
  `[do …]` element itself — the same value, the same Tier-1 address. Before
  this change the host journaled `[do 'ns/verb']` with every field dropped
  (a host-committed act could not be replayed from the journal) and handed
  `apply` a re-shaped `[intent verb= field=…]` attribute element. That body
  is retired cutover-first: posting it answers `ok=false
  reason=intent-form-retired` naming the canonical form; a claimed `actor=`
  that differs from a proven principal is refused (the old `role=` claim was
  silently ignored). Modules read a field as a child, `$intent/<field>`.
  Distribution spec §1.2 / §6.3 and `xap.md` §3.4 carry the rule; the
  authoring and client guides follow.

### Fixed

- **Nineteen playground examples taught something the binary does not do
  (#1170 Part A).** All measured against the shipped binary, not read:
  - The fourteen R-A1 casualties now call through `$` and compute:
    `[$concat]` → `'hello, world'`, `[$string-length "hello"]` → `5`,
    `[$contains]` → `true`, `[$nth (10,20,30,40) 2]` → `20`, `[$distinct]`,
    `[$reverse]`, `[$position]` → `2`, `[$abs -42]` → `42`,
    `[$substring "hello world" 6 11]` → `' world'`, `[$normalize-space]`,
    `[$name $e]` (examples 104 and 127), and `[$distinct [?concat $a $b]]`.
    `118-odd-even-partition` is the worst of them and read green: `[odd $n]`
    built a truthy data element, so the example that exists to demonstrate
    branching took the `then` arm for EVERY item; `[$odd $n]` now alternates
    `[odd-val]` / `[even-val]` as advertised.
  - The index-base drift that fell out of fixing them is re-derived from the
    run rather than patched: `nth` is 1-based inclusive (#1177) so example 72
    returns `20`, not the `30` its note claimed; `position` answers `0` — not
    `-1` — when the needle is absent; `substring` is 1-based inclusive, so
    `6 11` keeps the leading space.
  - Three notes taught the retired bare spelling even where their source was
    already right (`71`, `77`, `79`) — a reader who copied the note got a data
    element.
  - The four `[?sleep DUR :mock]` examples (`84`, `85`, `87`, `90`) passed an
    ATOM where the surface takes the bare word, so every one of them
    demonstrated a `CXER0100` arity error instead of the timing behavior it
    names — which is to say `[?await-all]`, `[?await-race]` and `[?cancel]`,
    three of the highest-value examples on the page, taught a parse error.
  - `35-cast-float-int` promised silent truncation, which the L44 exact lane
    removed deliberately; it now teaches the `CXER0290` refusal and points at
    `[$round]` / `[$floor]` / `[$ceiling]` as the explicit-intent spelling.
  - `142-set-union` bound two variables and then ignored both, hand-inlining
    the union as a literal; it now computes it with `[?concat]` and one flat
    `[?let]`.

- **Module defs are purity-checked at load (#1298).** The static purity check
  (code.md §6.5.x / D11 — a `pure` def, explicit or default, whose body calls
  a known-impure def or primitive refuses `CXER0233` at definition) ran for
  PROGRAM-level `[?def]`s only. `load_module` parsed every `[?def]` and never
  called the checker; `ensure_module_scope` turned those defs into closures
  carrying the DECLARED purity without inferring anything from the body. So a
  module could declare a default-pure def that called an impure sibling, load,
  and export it as a pure member — and every consumer that relies on the label
  (`journal fold` / `snapshot` reducers, `validate`, `simulate`, the
  `[returns …]`-pure surfaces) trusted a claim the engine had never checked.
  The same text at the top level was refused: a guarantee that depended on
  where the author put the def. Module bodies are the LARGER surface — the
  stdlib and every `[?lib]` import — and they were the unchecked one.

  The loader now runs the checker after Pass 1 (declarations registered) and
  the `[?lib]` recursion (imports resolved), because both are inputs: a
  sibling call resolves against the module's own defs — by either spelling,
  `[$name …]` and the bareword head `[name …]` (#1288's rule) — and a
  module-qualified call into an import classifies through the IMPORTED
  module's declared purity. A violation refuses the module at load with
  `cx-err:CXER0233` naming the def and the callee; `check_all` walks the defs
  in sorted order so the refusal is the same one on every run. Declaring an
  impure member is not itself a violation — only a pure label contradicting
  its body is. No shipped stdlib module changed: they were already consistent.

- **A default-pure `[?def]` calling an impure sibling is refused `CXER0233`
  by either call spelling, whichever of the two is declared first (#1288).**
  The def-time purity check was built over the def under check alone, so a
  call to a sibling — `[$bump $x]`, or the bareword head `[bump $x]` that
  dispatches as the same call (#55) — resolved to no def and no builtin and
  classified as pure; the walker did not record bareword heads at all. The
  check now sees every `[?def]` declaration of the program block (parsed
  once, before any is evaluated, so a sibling declared LATER counts) plus
  the closures already registered, and records a bareword head resolved
  against the defs ONLY — a bare `[now $x]` stays the data element it is
  (named builtins are reached only via `[$name …]`, code.md §6.5), so a pure
  def that builds an element named like an impure builtin is still accepted.
  Seven `program-purity-sibling-*` fixtures. Module defs remain unchecked
  by the loader — filed as #1298.

- **`--from=json --to=json` peak RSS on a 19 MB / 300k-record document:
  1,181 MB → 685 MB (#1226 re-measurement after #1208 + #1242).** The two
  post-parse passes on the JSON codec path — `apply_cx_type_sidecar` and
  `apply_lossless_structure` — rebuilt every Map, Array and Element on the
  way out even when nothing below carried a `cx:type` sidecar or a reserved
  `$…` / `cx:…` key, so the parse held up to three copies of the 144 MB tree
  live at once (`marked` peaked at 383 MB against a 144 MB tree; the pacer's
  2× goal then committed 16 arenas). Both walks are now identity-preserving
  (the RP-3 `flatten_node` rule): untouched subtrees come back as the very
  node that went in; rewritten ones are built exactly as before. `marked`
  now peaks at ~185 MB (tree + input + the streamed output). The emit lane
  was already streaming (#1242) and adds ~34 MB live. The remaining gap to
  the RP-5 ≤8× bar is pacer policy (goal = 2 × marked) and the span pool,
  which never trims on a monotone build-up — reduced to cx-home/v#6
  (mirror #1295): coalescing restamps `pool_gen`, so a growing free region
  never ages past the trim gate. The perf ratchet gains
  `convert.json_300k_arenas` (peak committed arenas from the vgc trace) and
  `convert.json_300k_ms` so the parse-side copies cannot return unnoticed.

- **The `cxel` live-memory lane 15.507× → 7.600× — an autotyped attribute no
  longer allocates an `AttributeMeta` to hold its type name (#1275).** Every
  parser that types an attribute (the CX element reader, logfmt, the binary
  and event readers, the AST-JSON reader) hands the type NAME to
  `new_attribute` through `AttributeMeta{ data_type: … }`, and `new_attribute`
  pooled it verbatim: 128,000 records of 112 bytes on the 32k-record element
  corpus — more than half the lane's live set — to say what `Attribute`'s
  inline `has_dtype` / `dtype` (RP-4) already say. `new_attribute` now routes
  the name through `set_data_type`'s round-trip guard, so `int`, `atom`,
  `date`, `duration`, … ride in the 56-byte `Attribute`; only a sized numeric
  (`u16`, `f32`, …) or a namespaced attribute still pools, and a namespaced
  attribute keeps its type inline too. `data_type()` answers the same string
  as before and the CX⇄XML `cx:attr-types` round-trip is unchanged. The
  `bench/repr` ratchet re-pins `BOUND_cxel` 16.30 → 8.00; the census reads
  `attr_meta=0`.

- **`bench/xap/commit_latency.cx` reported p50 = p99 = 9999999 while min /
  avg / max were sane (#1279).** The threshold bucketer walked a fixed ladder
  of µs thresholds and answered its own sentinel whenever the rank it needed
  fell between rungs, so the harness quoted a sentinel for a percentile that
  provably sat under the top bucket — identically on the pre- and post-change
  binaries of the #1246 measurement, which is how it was caught. Percentiles
  are now read off the sorted samples at the 1-based rank ⌈p·n⌉, and the row
  refuses itself (exit 3, no `[bench-row …]`) unless min ≤ p50 ≤ p99 ≤ max.
  The `SIZING.md` publish-p50 column re-quotes on the next `make bench-xap`.

- **`cx fmt` was a 26 s / 3.3 GB outlier on a 1.37 MB document (#1281).**
  `fmt_source` fingerprinted the program AST for the #400 meaning-
  preservation check by rendering it through V's generated debug `.str()`
  and byte-scanning positions out — a field-named dump of every node, twice
  per format (~1.5 GB of text each). The fingerprint is now a compact
  tagged writer over the same fields (positions excluded), every text is
  parsed once per lane, and the data reading is parsed once for both the
  candidate and the comment inventory. Same 26 s file: **0.60 s / 494 MB**
  (44× faster, 6.7× less memory), byte-identical output, fmt.cxd 22/22,
  idempotence unchanged. Against `--from=cx --to=cx` on the same bytes it
  is now 3.2× (was 26×); the residual is three necessary program parses
  (source, data candidate, round-trip proof). The perf ratchet gains a
  `tooling.fmt_8k_ms` row so the outlier cannot return unnoticed.

- **Pattern head-bind `[NAME$x]` captures the whole element (#1172, RULED:
  1172-Q1a).** The glued form is the head-bind for a Name head, as `*$x` /
  `:T$x` already were: name tested, `$x` = the matched element,
  unconditionally; the spaced `[NAME $x]` keeps rule 5's auto-unwrap. The
  false `[NAME * $x]` sentence and the "where supported by the parser"
  hedge are gone; §5.1 defines the head-bind; grammar [126a] splits the
  Name head. A head-bind with a body still matches its body.
- **Quoted patterns keep their binding markers (#1149).** `*$r` and
  `$n::T` survive `[?quote]` → `[?eval]`: the codec writes the markers and
  a marked binding rides the `<cx:expr>` hatch, read back by
  `cx.parse_pattern_binding`.
- **`[?splice E]` adopts members inside `(…)` and `[…]` literals (#1223)**,
  as code.md §6.4.3's table says.
- **The code-tree walker and the parser's bracket skipper consume `#` line
  comments, `[; …]` block comments and `[# … #]` raw spans (#1067).** A `]`
  in a comment no longer closes an element early; an odd quote or bracket
  in one no longer stubs it `unbalanced` (conformance/code.cxd projected as
  nothing).
- **code-diagram mints each def's node-id namespace from its ordinal and
  sanitized name (#1066, RULED: 1066-Q1a).** Two defs sharing an initial no
  longer share ids and lose bodies; the def-bearing goldens moved under the
  DR-8 mini-ruling.
- **All-int `/` chains fold exactly in i64 (#1072)** while each step
  divides exactly; the f64 fold rounded operands past 2^53.
- **`[proc-result]` reads the real wait status (#1073)**: `signaled` is
  WIFSIGNALED (a normal `exit 143` is not a signal) and `signal` names the
  delivering signal — the §2.3 attribute that was never emitted. **A
  timed-out pipeline reports every declared stage (#1075, RULED:
  1075-Q1a)**: a stage the deadline stopped before it started reads
  `exit-code=null timed-out=true`.
- **The text boundaries validate UTF-8 through a no-copy view (#1208).**
  `codec_text_boundary` and the parser entries copied the whole input into
  a `[]u8` (twice at the codec boundary) just to index it.
- **Gate hygiene:** the wall-clock assertions moved to a serial timing lane
  that `make test` runs after the -j storm (#1216); every conformance suite
  is claimed by a named lane (`check-conformance-coverage`, #1212); the xap
  umbrella serves a per-run copy of `registry/store` so it no longer races
  the xap-dist fixtures for the single-writer lock (#1274).

- **A bare def name in value position inside a function body is the callable, not a
  nullary call (#1231; code.md §12.2.3).** `[?def cm ($az $p $ap) [$authz:commit $az $p $ap
  approve-order …]]` handed `approve-order` to the commit as a VALUE at top level but
  INVOKED it inside the body — so a `[requires-at]`-pinned command refused `CXER4951`
  from a def body (the admission the commit recorded was never the one the invoke
  check saw: it saw the call's result), and an unpinned command executed its effect at
  `cx:propose` time. The evaluator now resolves a bare user/module def name in value
  position to the function reference in every frame; `$name` reads identically; the
  bracketed zero-argument `[f]` stays the call. Pinned by `cmd-029` and `authz-090`.

- **An out-of-set atom BODY validated clean (#1155).** `atom` was
  missing from the validator's scalar-shape set, so every clause on an
  atom-typed body — `[type status::atom [enum :ok :err :pending]]`, the
  enum campaign's own worked shape — was skipped outright, while the
  identical constraint in ATTRIBUTE position reported `S007`. The attr
  half was repaired long ago (fixtures `sv-060`/`sv-061`); the body half
  had no fixture and stayed dead.
- **`::[enum :ok :err]` was read as a STRING domain.** The ascription
  spelling of an enum forced its kind to `string`, so it reported `S005`
  against the very atoms it enumerated — the two spellings of one
  constraint disagreed. The ascription's kind is now inferred from its
  members (atom / int / bool / string).
- **Diagnostics render values in canonical spelling (schema.md §10.3).**
  An atom now reads `:gone` and a string `'gone'`; numbers, booleans and
  the temporal kinds read bare. They are distinct values in distinct
  kinds (`cxdm.md` §5.1, no coercion) and only one of them is ever in an
  atom enum's domain, so a message that rendered both as `'gone'` could
  not be acted on. Declared member lists render as the clause the author
  wrote — `[enum :ok :err :pending]`, not the retired `:enum [a,b,c]`
  flag spelling — and the same for `[pattern …]`.
- **The atom-map-key refusal is named in BOTH readings.** `{:name: 1}`
  answered `cx-err:CXERMAP-BADKEY` in the data reading but a generic
  "expected map key (…), got ':'" in the program reading. One
  prohibition (`cxdm.md` §2.6) now answers with one name. `cxdm.md` §2.6
  also gained the rationale note for that prohibition — the five grounds
  recorded so the question is asked once (RULED: EN-4).
- **An unreachable journal store is a FAULT, not a claim about the chain
  (#1293).** `[$journal:open "cx-store+xsp://…" "t"]` against nothing
  listening answered `E_JOURNAL_OPEN_FAILED: journal store rejected the
  open-time algo stamp` — asserting the store answered and refused an
  algorithm, about a store that was never reached, with the dial failure
  three causes down where a caller printing `@message` never sees it.
  `journal.md` §8 was already normative on both halves: `CXER4600` is for a
  backend that is *reachable* with an unusable partition, and inherited
  `store` faults "propagate as-is, not remapped". Now they do — when any link
  of the cause chain carries `CXER11xx` / `CXER0271` / `CXER0260`, that
  fault's code and message are the headline and the journal's step is quoted
  after it, with the original chain preserved. Applied at all 23 wrap sites,
  since append, head advance, entry pointers, rotate, compact, shred and the
  adapter-stream write shared the defect. The larger half was on the READ
  side, where an `[err]` was turned into ABSENCE — one helper's own comment
  said so — and absence then became a positive statement: a **read-only open
  SUCCEEDED** against a store nobody reached, answering `head-seq=0
  head-hash='genesis:'`; `create=false` answered a bare `CXER4601` "no
  partition for tenant" with *no cause chain at all*; and `verify` answered
  `valid=false reason='seq-gap'`, an integrity finding about a chain it could
  not read, where §3.6 has verify answering a finding and not a fault. The
  read helpers now keep absence and fault apart, and open, attach and both
  verify walks refuse on a fault instead of inventing a fresh or broken chain.

## [0.17.0] — 2026-08-27

### Changed

- **`cx --version`'s headline is a provenance claim, not an echo of the
  VERSION file (#979, RULED: CO-4).** Release-ness is now DERIVED from git
  state at build time: HEAD exactly at the annotated tag matching the
  repo-root `VERSION`, plus a clean tree, stamps `cx v0.17.0`; every other
  build stamps `cx v0.17.0-dev+<commit>` (`…-dirty` when the tree was
  edited). Before this, the headline reported the VERSION file
  unconditionally — and `VERSION` flips to the coming release at the *start*
  of a line's development, so every build between two cuts claimed a release
  that had not been cut, on the very line downstream BOMs and installers pin
  on. `-dev+<commit>` is a semver **pre-release** of `VERSION`, which is what
  unreleased source is: it orders before the release it will become. No
  second hand-maintained switch was added — `VERSION` plus git state decide,
  and `make -C vcx print-CX_RELEASE` reads back the single implementation.
  The `commit` / `-dirty` (#666) / `V fork` lines are unchanged.
  The release lane moved with the semantics: `scripts/tag_release.sh` creates
  the annotated tag **before** `make build-vcx` (a build that precedes its
  own tag cannot be at it) and its provenance gate now demands the bare
  `cx vX.Y.Z` headline; `scripts/release.sh` performs every artifact build —
  platform, the three §4 profiles, and the dockerized linux lane — at the
  tagged commit, with the merge to `main` moved after them (phase 2c),
  because being on `main` puts HEAD off the tag. The R2.2 profile gate
  enforces the expected headline on every staged tarball.

- **The exact lane's integral narrowing is saturation-free, and the int-only
  lane's overflow cells refuse (v0.17.0 release audit).** `$idiv`, `$floor`,
  `$ceiling`, `$round` answered a clamped `i64.max` for every integral result
  in `(i64.max, 2^64)` — `strconv.parse_int` saturates instead of erroring —
  and the band now answers bigint (L44's no-silent-saturation rule). The
  int-only lane stays CHECKED like the heads: `$div`/`$idiv`/`$abs` cells
  whose result leaves i64 (`MIN ÷ -1`, `|MIN|`) refuse `CXER3000` (was:
  saturated/wrapped, silently), and int ÷ int division computes in i64,
  never through f64 (quotients past 2⁵³ were float-rounded to the wrong
  integer with exit 0). Conformance pins the band, the refusal cells, and
  the divmod identity inside the band.

- **An unenforceable grant scope refuses on the C-ABI surface too
  (#1059).** `caps_apply_spec` — the grant parser behind
  `cx_code_eval_caps` and every embedder — dropped a
  `read=`/`write=`/`env=` suffix on the floor and installed the BLANKET
  grant, the same fail-open the five CLI parse sites had; it now returns
  the typed `CXER0274` refusal naming #1061, and `include/cx.h` states the
  one enforced scope (`net=host[:port]`). The journal's internal store
  writes carry `errs=:permit` per CO-8's ruled exemption (an error event is
  a first-class record), which the CO-2 store guard had been defeating from
  the plumbing — err-carrying events append and fabric-publish green,
  pinned in both suites.

### Errata — v0.16.0 release notes

- **The removal of `cx store-token` was omitted from the 0.16.0 notes
  (#968).** The verb was deleted at the stream-4 S3 demolition
  (`abaea9b9b`, RULED: R4.4-a / G1a / G2a) together with the whole CSRP
  bearer/RBAC plane, and shipped removed in 0.16.0 — but it appears under
  neither Changed nor Migration there. Stated now: `cx store-token` is gone
  from every profile, the `[auth …]` config section is a hard config error,
  and store credentials are XSP-AUTH principals — an ed25519 DID supplied
  through the `xsp-did` / `xsp-seed-env` open-opts, authorized by the
  `[xsp [grants …]]` table (grants present ⇒ deny-by-default). No shipped
  `cx` verb mints a seed or emits a `[grants …]` stanza, so a
  deny-by-default deployment provisions its first principal out of band;
  the successor bootstrap is under design (#969). The approved CLI and
  store-management-console specs are trued to match.

- **"stored documents … are unchanged" was wrong for cxpack stores written
  by v0.15 (#974).** The 0.16.0 Migration section says "Nothing else: cx
  source, schemas, stored documents, and wire formats are unchanged". The
  at-rest pack format did move: `8fafb76fa` (I1 crypto-agility §4, L34) gave
  the formerly-RESERVED u16 at pack-entry offset 6 a meaning — the hash
  multicodec — and made readers fail closed on anything but sha2-256
  (`0x0012`). v0.15's writer had been emitting a literal `0` into that slot
  while it was still reserved, so from 0.16.0 every v0.15-written store
  refused to open with `unsupported hash multicodec 0x0000`. That is a
  stored-format break, and it shipped announced as the opposite.
  **Fixed in this cycle (RULED: CO-1)**: readers accept exactly `{0x0000,
  0x0012}` — zero is read as the sha2-256 it always implicitly was, since
  v0.15 had no other hash algorithm to name — and every other code still
  fails closed. The first durable write to a store holding zero slots stamps
  them forward to `0x0012` in place, so no operator action is required: open
  the store and publish. A committed v0.15-shaped fixture
  (`vcx/tests/testdata/v015_pack_compat/`) pins open, read, and republish
  forever. The published 0.16.0 release notes are a separate artifact and
  are not rewritten.

## [0.16.0] — 2026-08-20

The **partition** release. v0.13.0 made CX consumable and v0.14.0 made a
deployment survive its own success; this release states what CX *is* — four
rings with a one-directional import contract — and makes that structure
enforced, buildable, documented, and demonstrated by a reference application.

Nothing here is a breaking change to the public surface (§9 versioning
rules); the partition is a separation of what already existed, not a
redefinition of it.

### Added — at the cut (2026-08-20)

- **The map-syntax settlement (#917, RULED: MSS-1…MSS-6, 2026-08-22)**: map
  values are one expression-shaped item in BOTH readers (unquoted prose
  refuses with quote guidance — the silent slot absorption that read
  `{a: 1 b: 2}` as one junk-string entry at exit 0 is gone); entries
  separate by comma or whitespace ([L85] amended, ratifying the shipped
  form); every ascription coercion arm is checked and a bare `::`-carrying
  token either ascribes or refuses (`{x: prose ::bool}` invented `false`
  before; `5::bogus` silently stringified); the **declaration-only entry**
  `{k: ::T}` lands — declared kind (the [157] KindName vocabulary), value
  ABSENT (not null), carried by cx text, round-trip XML (`cx:decl-kind`)
  and ast_bin v10, refused loudly by every lossy target; double-quoted map
  keys and checked key ascription now behave identically in both readers.
  `verify-doc-blocks` returns green (the xap.md typed-props fences parse
  as written, respelled per MSS-5).

- **The studio (#884)**: the visual editor over surface documents — an edit
  mode of the real web face (capability-gated by a `ux:edit` claim), with
  the layout-command vocabulary completed by `[ux:place]` / `[ux:remove]`
  (ux.md P0-105…P0-110), emitter-stamped selection resolution, inverse-command
  undo, and propose/commit flow.
- **Durable feed lineage (#764)**: XSP store data-plane resume cursors now
  survive daemon restarts — a per-substrate lineage sidecar turns the boot
  token into a durable epoch token (zero wire change); `CXER5020` narrows to
  wrong-epoch / below-retention-floor / above-head.
- **Semantic projections (#877, ANC-1)**: every lossy projection
  (JSON/YAML/TOML/MD/CSV/TSV/PSV) and the `$doc` binding read the RESOLVED
  document — aliases expand, merges apply — matching strict canonical's
  identity; default CX, the XML `cx:*` carry, and `--lossless` preserve the
  authored sharing.
- **Parse limits (#876, LIM-1/LIM-2)**: `spec/core/limits.md`, the
  `ParseLimits.max_input_bytes` embedder guard, and the amplification gate
  (node growth bounded, hard-asserted).
- **Session guest attach (#857)** and **HTTP/2 on the serve path (#875)** —
  landed at the cut (see their issues for surface details).
- **One-command editor install (#874)**: `tooling/install/` — signed
  tree-sitter parser with a headless load-proof (#883), lazy.nvim `dir=`
  spec, VS Code VSIX.

### Added — the surface-completion wave (2026-08-21)

The owner's directive for this window: it is the last chance to change
surfaces across the rings before production clients, after which every
change carries per-engagement migration cost. These landed under that rule.

- **`cx-stdlib/supervise` (#765)** — restart policies over monitored
  workers: `:one-for-one` / `:one-for-all` / `:rest-for-one`, per-supervisor
  restart intensity, per-child exponential backoff with window reset,
  dynamic children, an observable event stream, and supervision trees by
  composition. Pure CX over the shipped worker/monitor/select/channel/timer
  primitives — no new engine primitive, no capability.
- **`cx-stdlib/diagram` (#758, #889)** — the `code.md` §10.1.2 reference
  renderer AND the control-flow / entity / sequence renderer both move from
  V to CX. `code_diagram.v` went 3,219 → 69 lines and `diagram.v` 1,661 →
  399; the only effect left is one `dot` invocation under `subprocess`.
  §10.1.1's own sentence — "the renderer is itself a CX program" — is true
  for the first time. New caller-facing entry `[$diagram:of-source]`.
- **Uniform postfix path steps (#886)** — every program-position bracketed
  form's closing bracket now takes the compact step postfix (directive
  results, operator forms, every literal), not just bindings and calls.
  One rule, no special cases, nothing to migrate later.
- **The universal store model** — content-addressed piece storage is
  available across every substrate (memory, pack, object-per-key, SQLite,
  S3) and the server tier, with whole-document mode as the compatibility
  option; the six guarantees (universal dedup, version sharing, cross-tier
  object identity, self-verifying integrity, canonical round-trip,
  model-invisible API) are now normative in `store.md`.
- **Durable feed lineage everywhere (#764, #885, #887)** — data-plane resume
  cursors survive daemon restarts on local substrates, s3-rooted stores and
  the columnar backend alike. Zero wire change.
- **One-command editor install (#874, in-repo half)** — `tooling/install/`
  with a signed, load-proofed tree-sitter parser and a lazy.nvim spec.
- The `[?cx]` fixture generator is now CX (#856), the store examples lead
  with TLS (#745), and `cx -v` reports the DB engines compiled in (#520).

### Fixed — the surface-completion wave (2026-08-21)

- **`[?try-send]` silently lost values sent to fan-out channels** — it
  answered `[ok]` while the value went to a queue no subscriber reads. Found
  by sweeping every channel-delivery path after the same class was fixed in
  the scheduler's timer ticks; both instances are now pinned by conformance
  cases.
- **The scheduler's timer ticks never reached fan-out channels** at all — a
  dead delivery path nothing had exercised until the supervisor did.
- **`cx diagram --format=svg` emitted malformed SVG** — the source carrier
  was spliced into the document prolog, so every SVG the tool ever produced
  was invalid. It now sits where SVG 1.1 puts metadata, and validity is a
  gate with a negative case pinning the old bytes as rejected.
- **The `svg`/`png` diagram formats now require an explicit `subprocess`
  grant** rather than granting themselves one, and a denial is reported
  rather than silently substituted with the graphviz-absent fallback.
- **The guide silently truncated nine pages** past ~195 code spans, shipping
  two ring arcs at roughly a third of their length; the builder now refuses
  to emit a partial page.
- **The DSN diagnostic told you to rebuild your binary when your URL was
  malformed** (#520), and `sqlite::memory:` did not parse at all.
- **The libcx ABI gate compared vendored C++ symbols** and would have gone
  red on any toolchain rebuild with no CX change (#888); it now pins the CX
  surface and additionally verifies that every entry point declared in the
  public header is exported.

### Fixed — at the cut (2026-08-20)

- **#883**: macOS killed Neovim (and its spawning TUI) on every parser
  reinstall — the universal build shipped an unsigned arm64 slice and the
  installer overwrote the old inode; every parser binary is now ad-hoc
  signed, installed to a fresh inode, and load-proofed at install time.
- **#879 (CXP-1)**: the `[?cx …]` pragma registry is CLOSED
  (`include|schema|version|lint-disable|lint-enable`); unknown keys —
  including the documented-but-inert `output-target` — now refuse at parse
  with a named message instead of being silently accepted.
- **#878 (ENT-1)**: XML emission of entity references at item boundaries no
  longer glues text (`Cheese &amp; Pepper` round-trips); attr-position
  entity text is carried verbatim by design.
- **#881 (BP-1)**: explicit `axis::` steps on binding paths refuse with a
  precise diagnostic naming the compact-step surface and the rooted-path
  alternative (was a bare `unexpected token '::'`).
- **#882 (ARR-1)**: the collection read/construct split is normative —
  readers (`count`, `first`, `nth`, …) destructure any collection kind;
  constructors (`concat`) keep strict container typing. The engine was
  already right; the docs taught otherwise.
- **#880**: silent-acceptance sweep — lint config attr typos, unknown bench
  flags, and a doubled `CXER0100` error prefix all refuse loudly now.
- The guide generator no longer silently truncates pages past ~195 code
  spans (two recursion-ceiling walkers made flat; the builder now REFUSES
  to emit a partial page).

### Added — the four-ring partition

- **Ring 0 Data · Ring 1 Code · Ring 2 Platform · Ring 3 Ecosystem**, with a
  **one-directional import contract**: a ring may depend only inward. Ring 0
  is the format (values, identity, surfaces, schema); Ring 1 is execution
  (programs, capabilities, computation identity); Ring 2 is the platform
  (store, history, wire, services, operations); Ring 3 is the ecosystem
  (distribution, registry, marketplace, bindings). The boundary readers most
  often get wrong is stated once and held to: **the XAP host is Ring 2, the
  XAP marketplace is Ring 3** — running a feature is platform, discovering
  and installing one is ecosystem.
- **The contract is gated, not asserted.** Ring membership carries a tag
  checked by a gate; imports are checked against the contract; and a
  per-profile **extraction gate** verifies the ring artifacts byte-for-byte
  against the monolith over the full tagged corpus, so "you may adopt Ring 0
  alone" is a tested claim rather than a diagram.
- **Build profiles** — per-ring build artifacts with installer assets
  verified at the cut, so a consumer takes only the ring they need.

### Added — seven concept specs graduated to approved

Each moved from working to approved status, and each is now a **taught guide
arc** rather than a spec link:

- **the semantic value model** — what a CX value is, independent of syntax;
- **computation identity** — when two computations are the same computation;
- **bitemporal time** — valid time and transaction time kept distinct;
- **commands and effects** — the effect signature and what it admits;
- **the consistency vocabulary** — the words the platform uses for what it
  guarantees, defined once;
- **schema and event evolution** — additive migration, identity unaffected;
- **runtime representation** — how a value is represented while running.

### Added — a reference application

- **`reference/shop`** — an in-family XAP that exercises the model end to
  end: a committed cascade (PEP, journal, state as a fold), a **composite
  feature** whose derived noun exists in neither base, real packaging through
  the distribution engine with the compose gate standing at install time, and
  a **separate web client** (hypermedia, htmx) that keeps agent parity. The
  specs stop pointing at the tracker for an example.
- **`cx xap init`** — scaffolds a project that already composes and passes
  W1–W6 unedited.

### Changed — streaming throughput

- **Lazy record nodes.** The streamed-input path stops materializing a
  document to walk it: certified top-level children are scanned rather than
  parsed, and a record that is only ever yielded is never materialized at
  all. `[?for]` over a streamed document moved **14.7 → ~200 MB/s**, and
  `[?map]` — which streamed its output but materialized its input —
  **12.7 → 129.2 MB/s**, with its monotonic in-process decay eliminated and
  the §11.4.4 jitter clamp now passing.
- **The §11.4.4 streaming gate is not green yet.** The remaining criterion is
  throughput on the `[?map]` shape; it is tracked, and the threshold has not
  been relaxed to meet the implementation.

### Added — language surface

- **`[$present]`** — a presence predicate that answers "is this here",
  true for any value including a childless element and false only for
  absence. `[$count]` / `[$exists]` keep their content-arity meaning; the
  new predicate exists because those two answer a different question and
  every "did this step match" test written with them was wrong on a leaf
  element.

### Changed — error propagation

- **Element construction is operand-consuming.** A computed `[err]` in a
  child position now **propagates** instead of being adopted as a child, and
  propagation is transitive, so a refusal cannot come to rest inside a
  document at any depth. Previously a refusal spliced into a document had
  stopped being a refusal: it no longer short-circuited and `[?match]` could
  not see it. A **source-literal** `[err …]` is still data — the
  discriminator is position, not value — so err-shaped documents remain
  expressible.
- **Migration:** embedding a *captured* err as data no longer works
  (`[?let [= $e …] [report $e]]` propagates). Rebuild from its parts
  (`[report [code $e@code] [message $e@message]]` — path navigation does not
  propagate), or collect outcomes in a paren **sequence**, which is not
  element construction.

### Changed — XAP grammar composition

- **`[from …]` is checked.** A derived noun's source list takes one or more
  qualified noun references (`[from 'orders/order' 'shipments/shipment']`),
  and W5 requires each to resolve in the composed grammar. It was previously
  unvalidated free text beside a strict `uses` and `constituents` — and the
  check immediately caught the `cx xap init` scaffold shipping a dangling
  reference. Join *semantics* remain deliberately unspecified and uncomputed;
  no join algebra is committed.

### Added — the composition track (features as building blocks, ruled end to end)

- **Derivation semantics — the deriver as actor.** A derived noun is
  computed by a **declared deriver**: a principal bound at run assembly
  that reads within the noun's `[from …]` envelope and emits the noun's
  events as `actor: deriver:<name>` through the ordinary append — the
  system's derived state is always attributable. Derived nouns are
  **deriver-reserved** (a grammar verb declaring `[writes]` on one is a
  new W7 compose conflict); a grammar whose derived noun has no bound
  producer refuses at run assembly, never serving a silently empty view.
  `[$xap:derive]` is the commit surface; no join algebra is committed —
  engine evaluation, if ever, is an optimization of this same contract.
- **Archetype instantiation and the refinement contract** — third-party
  feature catalogs without forks. An archetype is an immutable,
  content-addressed feature document; an instance is a tenant-owned
  binding pinning its exact address, admitted to **rename presentation,
  add, tighten, and select** — repurposing an inherited name and loosening
  an inherited rule/type/signature **refuse** (removal cannot even be
  spelled), which is what keeps N customers from becoming N forks.
  Archetype fixes propagate by **re-bless only** (one recorded act per
  instance; the whole contract re-checks against the new base).
  `[$xap:instantiate]` is pure; compose receives the result as an ordinary
  feature. The reference pair ships: one attestation archetype instantiated
  as a retail review flow and a marketplace endorsement flow, composing
  clean together.
- **Granularity stops being taste.** The feature's internal graph under a
  **declared-edge set** (verb reads/writes, ordering/dependency targets,
  checked rule noun-lists, sub-noun typing, `[from …]`; keys and frames
  are deliberately NOT edges) makes boundaries computable: a spanning rule
  means one feature (the floor), **two connected components are two
  features wearing one name** (the ceiling — `[$xap:cohesion]`,
  report-first, and the components it reports are the split it would
  accept), and a feature graduates to marketplace/archetype status only by
  surviving **two genuinely different compositions**. Validity rules gain
  `nouns=` — a checked declaration of the nouns their sentences span.

### Added — ORIEL, the reference storefront, promoted

- **`spec/03-approved/xap/demos/oriel/`** is now the reference XAP's home:
  1,004 products, six departments, facets, baskets, four-step checkout,
  subscriptions, returns, reviews — **in a browser, in a terminal, and in
  a serial voice-style renderer, from declarations, with zero view code**
  (`diff` computes that claim rather than asserting it). Its six
  instruments run as their own CI lane (`make test-oriel-lane`), and the
  developer guide (`docs/dev/oriel-guide.md`) teaches building a surface
  the same way. The estate measures **one component** under the cohesion
  gate — the granularity discipline's own flagship evidence.
- **`product.rating` is derived, live**: the catalogue seeds it and a
  declared rating deriver re-records the mean from approved reviews
  (`actor: deriver:rating`) — the second deriver exemplar, visible on any
  product page after a review lands.

### Added — the ux projection capability, specified

- **`spec/03-approved/xap/ux.md`** is the normative home of the third
  projection: the same command/query definitions that serve the wire and
  the agent-tools face project **forms, tables, and live regions** —
  derived at render time, no UI manifest to drift. The spec pins the four
  keying regimes, the closed 45-member semantic vocabulary (gate-enforced:
  unknown members and unknown attributes refuse), the emitter contract
  (sole attribute author, strict CSP, escaping by construction), the
  hypermedia obligations (every state a URL; degrade without the kernel),
  the one-evaluator authorization rule (what is shown is what is allowed),
  and the accessibility clauses — with the terminal face as the mechanical
  keyboard-reachability fixture. Implementation rides the x-tier
  (`cx-x/ux` core + web/terminal faces); the guide teaches it as a Ring 2
  arc.

### Added — prebuilt downloads and editor distribution

- **Per-profile darwin-arm64 tarballs publish with every release** —
  `platform` (default) / `cli` / `embed` / `data`, resolved by the hosted
  installer (`curl -sSL https://cxhome.org/install | sh`; `CX_PROFILE=`
  selects the lean builds), each gated by extract-and-probe before
  publish, all under one `SHA256SUMS.txt`. The guide gains a **Downloads
  page** presenting the profile matrix as the ring ladder.
- **Editor tooling joins the release motion.** `tooling/neovim/` is a
  real plugin root — lazy.nvim/LazyVim consume it directly
  (`{ dir = "…/cx/tooling/neovim" }`) on Neovim 0.11's native
  `vim.lsp.config`, no nvim-lspconfig dependency, copy-file install
  retired. The release script packages the VS Code extension and
  publishes to the Marketplace/Open VSX when publisher tokens are
  present.

### Fixed — two owner-felt platform defects, found and closed same-day

- **`[?match]` arm attempts stopped deep-copying the closure table** — a
  per-arm full environment clone made per-node dispatch scale with closure
  fatness; ORIEL category pages had reached ~3.6s. Renders returned to and
  beat the recorded baselines (category pages ~0.13s, the gate walks 80×
  faster); the whole fixture corpus's runtime halved. Gate 15's numbers
  are queued for re-measurement on the perf campaign.
- **SSE subscriber fds leaked on mid-dispatch disconnect** — a browser
  navigating ~1s/click made every page's feed FIN race its own dispatch;
  the leaked registry entries meant recycled fd numbers received **other
  visitors' frames** and swallowed their own requests ("pending" hangs).
  Close notification is now a fan-out with one purge point, invoked on
  every close path and defensively at accept.
- **A hidden page releases its feed's connection-pool slot** — browsers
  cap HTTP/1.1 at six connections per host and the liveness contract
  holds one SSE feed per page, so a handful of open tabs starved
  navigations. The web kernel now closes the feed while a page is hidden
  and reconnects on visibility; a background-opened tab takes no slot
  until first viewed. (The structural fix — HTTP/2 on the serve path,
  reusing the platform's existing RFC-7540 codec — is queued.)

### Fixed

- Roughly 150 tracker issues closed across the language core, standard
  library, V runtime, tooling and XAP — including a signal-free thread
  suspension for the darwin collector, and a sweep of correctness defects
  found by the partition's own gates.
- **Engine-side findings from the documentation audit**: the shipped
  `cxstore.service.cx` operator template could not boot the daemon it
  documents (retired `[auth]` block → the real `[xsp [grants …]]` shape);
  the LSP's semantic-token directive list carried only the pre-reshape 37
  names against the registry's 80; two binding manifests declared MIT
  against the repo's Apache-2.0 license.

### Documentation

- **The guide is restructured on the rings** — six navigation groups (the
  four rings plus orientation and reference), the standard-library pages
  indexed under the ring that owns each pack, and the seven graduated
  concept specs written as teaching arcs. A reader can answer "what is Ring
  N, what may it import, and what can I do with only that ring" from the
  guide alone.
- **The guide is designed** — a coherent visual system (drawing-office
  chrome with monograph body typography): a sheet frame and title block on
  every page, the ring model drawn as an annotated engineering figure on
  the landing, ink code panels with paper output prints, and the
  playground retinted to the same family. Inline emphasis in prose now
  renders (the corpus carried ~900 unrendered spans). Works served or
  double-clicked (`file://`).
- **The guide is trued** — a full verification audit tested every
  checkable claim against the live binary and corrected several hundred
  stale or fictional ones: invented CLI verbs and flags, a fictional
  limits/env-var surface, wrong error codes, an inverted canonicalization
  story, fabricated binding APIs and capability-bit tables, and stale
  perf numbers. Where the docs described a surface the engine should
  have, that became a tracked decision, never a doc claim.
- **`x/term` specced** rather than retired, and `ROADMAP.md` trued to this
  release line.

## [0.15.0] — 2026-08-03

The **toolchain** release: the vendored V compiler moves from the 0.5.1-era
base to **upstream V 0.5.2**, carrying the cx fork's full memory-management
series forward — plus two sharp fixes surfaced by the upgrade's own
validation battery. Thin by design and shipped fast: the upgrade is a
foundation change worth isolating from feature work. No breaking changes.

### Changed — V toolchain (V 0.5.2)

- **`third_party/v` → upstream tag 0.5.2** (#657): the 79-patch fork series
  rebased as 76 commits (evicted add-remove pairs flattened and proven
  byte-identical first; usecache interface-index hunks superseded by
  upstream's own fix). cx compiles with **zero source changes**. In-window
  upstream wins include cgen sumtype/generic correctness fixes, `-usecache`
  repairs, mbedtls TLS-handshake hardening, and array micro-perf.
- **NEW fork patch — the vgc conservative-retention contract**: two upstream
  array changes (delete-path zeroing of vacated slots; nil-data
  zero-capacity arrays) each independently caused sweep-while-live
  use-after-frees under the cx collector at high mutator counts — invisible
  under Boehm, found by the concurrency-soundness gate at N=24 (132 oracle
  catches + 13 crashes per 15 rounds pre-fix; zero after). Under `$if vgc`
  vacated slots keep their bytes and empty arrays keep a real buffer; all of
  upstream's perf work is kept. Upstream's closure-lifetime reclamation is
  **kept on** — exonerated by the same gate once the real culprits fell.
- The #613 uncollectable contract restored at upstream's relocated
  closure-ctx allocation site; C-error telemetry (new in 0.5.2, phones
  bugs.vlang.io) defaulted **off** — opt-in via `V_C_ERROR_BUG_REPORT=1`;
  vc bootstrap pin regenerated and verified by a fresh-clone `make`.
- Validation: soundness ladder N∈{1,4,8,16,24} on macOS + N=24 in the Linux
  container — zero catches, zero crashes; full test battery + conformance
  green; perf at parity. The soundness gates now take `VFORK_ROOT` /
  `VFORK_SRC` / `VFORK_V`, so a candidate fork tree is arbitrated **before**
  the pin moves.

### Fixed

- **Embedded journal-bound ingest restored to baseline** (#662): v0.14.0's
  demand-paged store load routed every first object touch through the pack
  backend's documented *cold* path — a directory scan plus a probe of every
  pack, per call — collapsing embedded ingest 2881 → 91 events/s. Fixed
  with an object-location index (hash → pack, filled where pack indexes
  are already read, lazily repaired after folds) plus an MRU pack reader.
  **91 → 2861 events/s**; remote path, commit latency, and checkpoint boot
  unchanged; structural regression guard added.
- **`[$http:sse-connect]` sends `opts.headers`** (#661): the subscription
  GET was the one request shape that dropped caller headers, so the XSP
  proof headers required by the identity model had nowhere to ride — a
  CX-native client could not subscribe to an auth-enabled host at all.
  Managed fields stay ignored-not-errored; CR/LF injection refused.

## [0.14.0] — 2026-08-02

The **eventing + endurance** release. v0.13.0 made CX consumable; v0.14.0
makes a CX deployment survive its own success. Two arcs dominate: **cx
fabric** graduates from a design note to a served platform tier — durable
and transient event planes over XSP, with DLQ, request–reply, consumer
groups, failover, and a NATS bridge — and the **journal + store grow a
lifecycle**: rotation, tiered retention, cold archive with chain anchors,
and demand-paged loading, so cost tracks the *working set* rather than
lifetime volume. Between them sits a sustained performance campaign that
moved remote ingest from ~16 events/s to ~660, and a fail-loud sweep that
closed a family of silent-wrong-answer defects in the evaluator.

No breaking changes.

### Added — cx fabric, the eventing platform

- **fabric v1** (#518, #531): durable + transient event planes over XSP —
  embedded core, served tier (`cx fabric-serve`), XAP coordination, and a
  webhook adapter. A durable fabric stream *is* a journal stream, so
  ordering, hashing, and verification come from the journal contract
  rather than a parallel implementation.
- **Delivery conventions** — DLQ + redelivery policy (#543), request–reply
  over XSP request/reply frames (#544), and a **NATS bridge** mapping
  subjects ↔ streams/channels for legacy seams (#547).
- **XSP §5 adopted** (#560, #519): heartbeat, credit-based flow control,
  and reconnect-resume; `xsp.md` graduated to `03-approved`.
- **Multi-event publish** (#607): one wire turn, one receipt per batch.
- **Journal rotation** (#640) — `journal-rotate` / `[rotate keep-n=N]`:
  seal every stream at its own boundary, move the hot window to a fresh
  store, and record each sealed predecessor in a walkable **segment
  index**. Copy-then-swap, so a crash mid-rotation leaves the live chain
  intact; the swap *is* the eviction.
- **Tiered retention** (#636) — `[retention sweep-ms=… [stream name=…
  hot=N archive=… hold=…]]`: per-stream hot windows swept automatically,
  sealed-segment cold archive, **chain anchors retained whether a segment
  is archived or dropped** (nothing is silently lost), and a legal hold
  that suspends archival and truncation.
- **Alias remoting over CSRP** (#645): `aliases` / `aliases-set` with
  explicit per-name presence — a miss is a *server-asserted* absence, not
  a guess — plus an optional compare-and-set for conflict-safe pointer
  advances. Byte-source remotes keep the honest refusal.
- **The journal rides a served store** (#644, #655): a fabric mount can
  point at `cx-store://`, completing the self-hosted topology.

### Added — XAP

- **Actor-aware feature readouts** (#647): `readout($store, $t, $actor)`
  receives the request's resolved principal, so a per-principal lens folds
  server-side instead of shipping a full read-model to every client.
- **Event-source binding + durable cascade commits** (#582, #583): a XAP
  runtime can drive folds from a fabric subscription or journal tail, and
  its acts are externally observable rather than in-process only.
- **Serve surface**: parameterized panel routes (#578), configurable mount
  and cascade routes (#567, #570), SSE **changed-panel** frames derived
  from commits (#609), and the §3.6 context→composition resolver entry
  (#535).
- **Surfacing-response recording** (#553) — the ramp fold's second input.

### Added — language & stdlib

- **`[?loop]` with `[break]` / `[continue]`, and `[?do]`** (#550): the
  condition-driven loop and evaluate-for-effect sequencing, with
  all-explicit exits (a branch that forgets its exit word is a
  diagnostic, never a silent wrong answer).
- **`%` as modulo** (#598), joining the arithmetic family.
- **Per-thread PRNG streams + instantiable generators** (#625) —
  `[$random:new]`, `gen-*`: `[?worker]` threads no longer race a
  process-global RNG.
- **`CX-L007`** (#610): aggregation over a simple field accessor now warns
  with the sanctioned idioms — the §6.2 count-composition trap,
  machine-caught.
- **`[$store:verify]`** (#637): the whole-graph integrity pass as an
  explicit, on-demand operation.
- **HTTP query strings** reach `GET` handlers (#627).

### Performance

- **Remote journal-bound ingest: ~16 → ~660 events/s.** The arc runs
  through pipelined batch appends (#593), coalesced SSE pushes + a render
  cache (#594), fold checkpoints with suffix replay (#595), server-side
  per-event write elimination (#614), receive/push cadence (#617), and
  finally the delivery pump leaving the sequencer lock (#642) — which
  lifted the publish leg to the receive ceiling (**663/s** measured at
  K=2000, ~1.9× the post-#617 steady state).
- **Journal appends are O(delta) in store size** (#603): delta-scan
  bookkeeping + size-tiered segment folds; the daemon no longer saturates
  at idle on routine deadline polls.
- **Fold-side compaction** (#606) and **checkpoint persist off the commit
  path** (#604) bound in-memory fold growth and remove the periodic
  O(state) latency spike.
- **Demand-paged store load** (#637): opening an object-graph store
  populates only the refs layer; objects page in on first touch through a
  self-verifying getter. Measured on a 40,000-doc store: **0 objects
  resident at open vs 200,001** eagerly.
- **`bench/xap`** (#608): a CX-native throughput harness (ingest rate,
  commit latency, render cost, boot replay) with a locked scenario ladder
  in `SIZING.md`, now carrying a `hot=` window column as the primary cost
  dial.

### Fixed — fail-loud (silent wrong answers)

- **Module-imported code evaluates identically to program-context code**
  (#646): derived evaluation frames (`[?let]` / `[?loop]` / `[?for]` /
  match backtracking) dropped the lexical-position fields, so a `[?fn]`
  created under one inside a module def captured the *importing program's*
  scope. Dollar-form sibling calls raised `no callable`, bare-form calls
  silently self-evaluated to data elements, and `[?str]` interpolations
  surfaced masked CXER0100 errors — all only under `[?lib]` import.
- **`$first` returned the whole collection** for `$filter` results (#529);
  **err values vanished** in unobserved `[?let]` bindings (#530);
  **absence in call position** misdiagnosed as `no callable` (#536);
  **`[?for] [where]` calls never matched** (#537); **`[?element]` as a
  call argument arrived as absence** (#540); **`[?async]` never ran
  without `[?await]`** despite §10.5.1 specifying eager spawn (#541).
- **`$cx:emit` emitted unescaped single quotes** inside single-quoted attr
  values, so output re-parsed wrong or not at all (#563); **CXPath over an
  `[err …]` yielded zero matches**, turning parse failures into silent
  empties (#565); a **parsed MapNode was unnavigable** (#618).
- **Store integrity**: `put-doc` of an element tree failed to round-trip
  (#564); collection kind flipped across put/get (#566); replayed record
  scalars lost string typing (#620).

### Fixed — durability & concurrency

- **Crash consistency** (#624): the journal store corrupted on unclean
  shutdown, then SIGBUS'd or refused on reopen. Two-pass replay with a
  structural torn-tail discard; 0/40 corrupt across a kill-at-any-point
  harness.
- **Shared same-root store handles** (#628): two writable in-process opens
  of one root collided on segment numbering — they now share the live
  handle or refuse loudly.
- **SEGFAULT in `store_cxpack_load`** when a source pump re-opened a
  `file://` journal already open in-process (#613, with the underlying
  fork-side GC fix).

### Fixed — toolchain, build, packaging

- **Public mirror builds from a clean clone** (#491, #504): the V
  bootstrap and fork makefiles no longer float on remote HEADs.
- **Self-contained darwin artifact** (#573): RE2 vendored and linked
  statically, dropping the Homebrew/abseil dylib chain.
- **WSL2 source build** (#643): root-caused to an uninitialized submodule
  plus a stale fork branch; the patch branch now tracks the pin.
- **Bindings**: the retired `:table[` opener purged from Go/Rust/Python
  (#509); Rust `arrow`/`parquet` features compile (#511); six Python test
  files wired into a Makefile lane (#512).
- **Test harness**: daemon-spawning tests tether their daemon's lifetime
  to the spawner (#648), and the in-module suite gained the same
  classified-retry contract as the black-box suite.

### Notes

- The **CX partition** (#516) — ring extraction per use case — remains the
  next release's headline and is unchanged, deliberately design-gated.
- The hosted `https://cxhome.org/install` one-liner is still blocked on
  GitHub Pages certificate issuance (#508); install from the release
  artifacts or from source.

## [0.13.0] — 2026-07-16

The **platform + consumption** release: the cx store grows a
content-addressed engine and a single-node production service tier, XAP gains
the full feature-distribution pipeline, build-gated database access to
external engines lands, and a deep reliability campaign hardens the whole
serve plane. One breaking change (store scheme cutover, under **Changed**).

### Added — CLI & consumption surface (the July release-readiness campaign)

- **`cx select 'PATH' [FILE]`** — first-class CXPath query verb: canonical-CX
  matches one per line in document order, attr-value unwrap, exit 0/1/2
  (owner decision on the former misc/cli.md phantom; the spec's `cx run` /
  `[?print]` / `[?return]` fictions are deleted) (#462).
- **`cx FILE --data=INPUT`** binds the companion document as `$doc`/`$input`
  on the run surface (caller input wins over in-document data roots), and
  **unknown flags are hard exit-2 errors** — the silent-swallow class that
  left four flagship tours running empty is gone (#415). All four tours run
  end-to-end as documented.
- **Registry-driven help** — one `SubcommandSpec` table drives dispatch and
  `--help` (all 20+ verbs listed, uniform per-subcommand `--help`, capability
  flags and conversion lanes derived from code, not prose) (#417); `cx demo`
  rewritten to current surface with fail-loud steps (#418); `cx version`
  verb (#426); shell completions rebuilt from the dispatch with a drift gate
  (#423).
- **Hosted install** — `curl -sSL https://cxhome.org/install | sh`:
  platform-detecting installer with SHA-256 verification, served from the
  Pages site bound to `cxhome.org`; `docs/dev` operations guides published to
  the public mirror (#426).
- **Public clean-clone integrity** — the V fork pins its `vc` / tcc /
  macports-legacy bootstrap inputs (deterministic offline builds), the
  public mirror ships the submodule + a curated CI that only calls public
  targets, and public `make test` runs under a real C compiler
  (#491 #504 #505).

### Added — lossless conversion contract

- **The `$tag` envelope**: `--lossless` JSON and YAML now recover element
  documents **byte-identically** (strict-canonical eq) — element-vs-map
  shape, attr-vs-child distinction, mixed-content run order, anchors/merges/
  ids, and `[table]` payloads all survive (owner decision 6b; conversions.md
  §2.2.1/§2.3.1) (#475).
- **Typed value carriers**: per-object `cx:type` sidecars (JSON) and
  `!!cx:T` tags (YAML) for atoms/decimal/bigint/dates/durations; per-item
  carriers in array positions; non-string map-key sidecars; bytes emit
  base64 per the spec table (#444 #458 #485).
- **Table images in every lane** — XML `cx:cols`/`cx:row` (lossless
  round-trip), AST-JSON `cols`/`rows` with import inverse, Markdown GFM pipe
  tables, ast-bin v9 table records, semantic-projection `_` convention for
  attrs+table (#413 #443 #464 #478).
- **YAML import correctness** — block sequences of mappings import complete
  (the silent data-loss class), flow collections (`[1, 2]` / `{k: v}`) parse
  as real containers, and the emitter stops over-quoting (#412 #440 #441).

### Added — documentation, guide & examples

- **Guide rebuilt and gate-protected**: fail-loud build (a failing section
  kills the render), a snippet gate that executes every taught example
  against the live binary, and a retired-surface scan that catches
  parseable-but-wrong forms; ~65 stale taught examples rewritten to current
  surface (#425).
- **Four new guide sections** — capabilities & permissions (`--allow-*`),
  operations (process model, env knobs, daemon smoke-tested), the store
  platform, and XAP feature distribution — every command verified live;
  the guide now renders 20 sections (#425 #450 #476).
- **Examples overhaul** — modern `[table[…]]` demos (typed columns, CSV
  lane, eq round-trip), a `.cxs` schema + `cx validate` walkthrough, a full
  README index, format companions regenerated by `make examples-regen` so
  they cannot drift, and the playground wasm/examples publish made
  structurally atomic (#424).

### Added — editor tooling

- **Neovim**: the vim-regex fallback is usable again (first `[; ]` comment
  no longer swallows the buffer; numbers, dotted atoms, CXPath axes, `#id` /
  `@ref` / `&anchor` all highlight), the tree-sitter grammar no longer
  corrupts on `#id`, a 17-case corpus suite guards it, the parser installs
  as a universal binary (Rosetta Neovims), and ftplugin/indent files ship
  (#420).
- **VS Code**: the packaged extension actually runs (esbuild-bundled LSP
  client — the old `.vsix` crashed on activation), the grammar catches up
  three surface cutovers (DC directives, nested-directive highlighting,
  prefix predicates, triple-quoted strings, lexicon-true numerics), snippets
  are all valid current surface, and packaging is reproducible (#422).
- **Shared**: LSP docs mirror the live `initialize` capabilities, the
  TextMate grammar is single-sourced with a byte-identity check, and the
  approved bracket de-emphasis scopes are implemented in both editors
  (#423).

### Added — cx store: content-addressed engine

- **Content-addressed multimodel store engine** (Phase 1; #75 #80–#89) — a
  universal subtree object model across substrates (mem / file / sqlite / s3)
  plus a document model, on one canonical URI surface (#129).
- **Incremental cxpack persistence** — segment packs, append-only manifest,
  compaction; xor8 membership filter; inline-node object format; object-graph
  introspection (object count + dedup ratio) on `/metrics` (#129).
- **Pluggable storage seams** — the storage-backend seam and the object-level
  `ObjectBackend` seam (#76); a columnar Parquet/Arrow document backend.
- **Networked backends + CSRP** — s3 / http / ftp / sftp substrates and the
  `cx-store://` remote protocol (#78 #90 #91 #100 #106); remote `store:query`
  pushes filters to the server instead of returning silently empty (#119).
- **Encryption-at-rest** on the pack, object-per-key, sqlite, and s3
  substrates — AEAD envelopes, KMS seam, fail-closed in both mode
  directions (#114 #229).
- **Two-tier identity** — Tier-1 lock-and-name + Tier-2 code identity
  (`put-def` / `get-def`) (#79 #82), with strict-canonical
  anchor/alias/merge expansion per canonical.md.
- **Directory tree ⇄ store ingest/sync** — dir-sync recipe (`.cx` code +
  `.cxd` data), continuous filesystem watch on real inotify/FSEvents, CX code
  storage (#128); `[$store:modify-doc]` completed: nested-target select,
  child remove, CXPath step predicates, and the `[using FN]` computed
  per-node replacement action (#134 #141).

### Added — cx store: production service tier (#105)

- **`cx store-serve`** — a multi-threaded CSRP daemon: static / JWT / DID /
  OIDC authN, RBAC + store-per-tenant isolation, Prometheus `/metrics` +
  OTel traces + structured logs, sd_notify health probe, systemd/Docker
  deploy artifacts.
- **gRPC interface** with normative CSRP parity — full op surface
  (iter/query/modify), concurrent multiplexing, and the `cx-store+grpc://`
  client transport; HTTP/2 hardening (CONTINUATION cap, RFC error codes,
  strict proto3 decoder) (#222 #223 #224).
- **Wire & lifecycle** — CSRP binary wire (cxbin bodies + length-prefixed
  frame stream) on client and server (#182 #196); HTTP/1.1 keep-alive and a
  client connection pool (#234); graceful drain with readiness-probe grace
  (#233); capability discovery at open.
- **Admin plane** — status / gc wire ops and tenant-filtered mounts
  enumeration, with gRPC parity and CX bindings (#248); **runtime config
  reload** — validate-then-swap engine, SIGHUP + config-reload op, live TLS
  cert rotation (#251).
- **Client libraries** — thin Python / Go / Rust clients driven through the
  one V protocol core, with query/iter and typed errors (#197).
- **Phase-2 hardening waves (W0–W15)** — data-loss closed (op-lock
  serialization, persist-error propagation, S3 auth honesty, wire CAS:
  #213 #217 #218 #220 #221); lifecycle (cxobj open, TLS bind, env-secrets,
  watchdog, bounded drain, framing: #180 #181 #183 #186 #187 #199 #211
  #219); silent-partial guards (#185 #192 #209); observability (child
  spans, context propagation, byte counters, async OTel export: #200 #202
  #207); fail-closed residuals (unknown-store CXER1710, subtree+/compression:
  #203 #204 #205); CSRP wire-conformance parity matrix (#208).
- **Store management console contract** locked in the approved spec, plus the
  `cx store-token` bootstrap helper (#249). The console itself ships from its
  own repo.

### Added — XAP feature distribution

- **The distribution staircase (M0–M6)** — the composition engine
  (`[$xap:compose]` / `compose-report` / `resolve` / `grammar-hash` as pure
  builtins, integrated compose→runtime); packaging (`pkg-tree` / `pkg-seal` /
  `pkg-sign` / `pkg-publish` / `pkg-fetch` / `pkg-verify` / `pkg-install` /
  `pkg-requires-closure` / `pkg-catalog`); entitlement VCs (`license-issue` /
  `license-verify`); git-repo-as-registry; the market dogfooded as a XAP.
- **The deployment host** — `[$xap:host]`: a XAP server is data plus
  adapters, zero bespoke server code; `pkg:` module loading + the feature
  runtime contract; host extend seams (adapter-first routing, prefix routes,
  host-push, apply-refusal).
- Specs: the grammar-composition algebra and the feature distribution &
  market spec (02-working); the market-as-a-product and payment rails remain
  specified, not implemented.

### Added — database access: external engines (build-gated)

- Engine-neutral SQL/K-V surface — `[$sql-open]` / `[$sql-exec]` /
  `[$sql-query]` / `[$sql-close]` and `[$redis-open]` / `[$redis-cmd]` /
  `[$redis-close]` — with per-engine builds: `-d cx_db_sqlite`, `-d cx_db_pg`,
  `-d cx_db_mysql`, `-d cx_db_redis`; Parquet / Arrow-IPC file I/O behind
  `-d cx_arrow_files` (also `cx table dump/load --to=parquet|arrow`). The
  default build links none of them and says so (CXER1100); opens are
  capability-guarded.

### Added — language & stdlib

- **Full lossless JSON / YAML lanes: the `$tag` structure envelope** (#475,
  folding in #485 item 2) — `cx --to=json|yaml --lossless` now emits element
  documents as a reserved `$tag` envelope (`$tag` / `$anchor` / `$merge` /
  `$id` / `$type` / `$ref` / `$attrs` + `$attr-types` / `$children` /
  `$cols`+`$rows`; multi-root under `$doc`), so a CX→json|yaml→CX round-trip
  recovers the document byte-identically (strict-canonical eq): element-vs-map
  shape, attr-vs-child distinction, mixed-content order, anchors/merges/ids,
  tables, and typed values all survive. Typed values gain position-independent
  carriers: the per-item `{"cx:T": …}` JSON carrier for array positions and
  the `cx:key-type` sidecar for non-string map keys (YAML rides its native
  tags). User keys that look reserved escape behind `cx:k:`. Import
  reconstruction is unconditional (reserved `cx:`/`$` protocol shapes), the
  default idiomatic lanes are untouched, and the whole `examples/*.cx` corpus
  round-trips through both lanes as a conformance matrix
  (conversions.md §2.2.1/§2.3.1).
- **Graded similarity: the `~` core operator + `cx-stdlib/similar`** (#108) —
  `[~ a b]` / `[~ a b $pred]` returns a `[similar score=… band=…]` element
  (truthy iff `band=:match`), defined once and applied uniformly: cxpath
  predicates (`//vendor[~ $_@name "x"]`), `[?match]` `when` arms, `[?if]`, and
  the collection verbs. New core verbs `join` (labeled linkage,
  `:greedy-best`/`:top-k`/`:all-above`/`:optimal` Hungarian selection),
  `sort` (ranking, `similarity-to` keys), vocabulary `validate`; `contains`
  gains sequence membership + graded best-match; `distinct`/`group-by` gain
  predicate-driven clustering (`:transitive-closure`/`:complete-linkage`/
  `:singletons` with cohesion). Module ships ten scorers (Jaro-Winkler,
  Levenshtein, true Damerau-Levenshtein, token-set/sort, Jaccard, cosine,
  Double Metaphone, numeric, temporal), ft-delegated normalizers, per-field
  weights, caller-supplied decision cuts (never baked in), and the
  known-verdicts resolutions tier for review-resume. Errors CXER4900/4901.
- **`cx-x/adjudicate`** (#376) — out-of-band agent adjudicator for the
  `similar` review band: consumes review-band `[pair …]` elements and
  produces the `[resolution verdict=… decided-by='agent:<model>' …]` records
  the known-verdicts tier consumes, composing `cx-x/llm:complete` under a
  scoped net grant. Runs *between* runs — each run stays deterministic;
  unparseable model replies default to `:review` (never silent promotion).
- `[?str]` interpolation holes accept full expressions (#66).
- Raw triple-quoted strings `r'''…'''`; `strings:replace-exactly` +
  `io:edit-file` surgical text edits (#93).
- `cx-x/term` — raw-mode terminal input + `term:select` multi-source
  wait (#30).
- One concurrency-degree spelling: `[par N]` / `[par max]` (#95); `[par]`
  redesigned to own its width — bounded pools, real for-par, HTTP fail-loud
  cap (#94).
- CX-L006 lint — flags pure single-binding `[?let]` staircases
  (detect-only) (#65).

### Reliability — concurrency & memory

- **The `#57/#58/#63/#145` GC sweep-while-live UAF lineage is root-caused and
  fixed** — the allocator fast paths were not atomic w.r.t. the async-signal
  stop-the-world: a mutator frozen mid-allocation could have its tiny-allocator
  cursor invalidated (→ near-NULL buffer handed out, the field `string_clone`
  SIGSEGV) or its in-flight slot claim swept out from under it (→ one slot,
  two owners). Concurrency-soundness gate green at every reactor/worker count
  on macOS and Linux, including under CPU-load amplification.
- **Concurrent `[?worker]` threads are the default** — `[?worker]` now runs
  its body on its own thread, matching the spec's "runs concurrently with
  siblings" semantics (§10.4.6). The interim synchronous run-to-completion
  default (kept while the UAF above was open) is retired;
  `CX_WORKER_THREADS=0` remains as a diagnostics-only escape hatch (#58).
- **The per-`[?let]`/`[?for]` full-environment clone is gone (#272)** — the
  evaluator no longer clones the whole environment per binding/iteration
  (loaded p99 latency 692 → 61 ms in the field case that surfaced it);
  the pacer livelock at the soft heap limit is fixed with it.
- **vgc adaptive pacer (#71)** — transient allocations are reclaimed by
  construction; the per-loop collect crutches are retired; a distinct
  thread-return-box UAF fixed.
- **Terminal heap exhaustion dies loudly (#277)** — an OOM panic with
  forensics (arena census, allocation site) instead of a SIGSEGV in the next
  array growth; `VGC_MAX_ARENAS` can lower the ceiling for testing.
- **Store `file://` persist and open are fully streamed (#283)** — the
  monolithic whole-index encode/decode buffers (a heap-staircase death
  trigger past 64 MB) are gone from both the snapshot and replay paths.
- Churn-paced reactor GC bounds `http:serve` RSS (#131); signal-suspend STW
  on macOS makes multi-reactor `http:serve` sound on macOS + Linux (#145).
- Deterministic worker cancellation — blocking channel send/receive are real
  §10.5.4 cancellation points.

### Reliability — serve plane & networking

- **Handlers run off the reactors** — reactors do I/O only; a bounded
  executor pool runs handlers and overflow answers 503, so a slow handler can
  no longer freeze the HTTP plane (#275).
- **SIGPIPE immunity + backpressure-correct fd writes** on the serve path —
  a peer RST no longer kills the process (#273 #276).
- The whole-request HTTP client timeout is enforced — CXER4534 (#275).
- Datagram sockets honor read deadlines — `recv` / `recv-from` raise
  CXER4507 instead of blocking forever (§3.7).
- SSE subscribe ack is atomic with topic registration — no missed-push
  window (#28 #124).

### Changed

- **Element-construction attributes are strictly scalar (breaking; owner
  ruling on the code.md §6.4.1 / validate.md §3.5 conflict)** — any
  non-scalar evaluated attr value raises `CXER0100` with a child-element
  hint; the canonical-stringify seam is removed. validate.md's structured
  vocabulary moves to child elements (`[enum v …]`, nested `[schema …]`,
  `[extends $Base]`); the retired attr spellings fail loud (`CXER1603`)
  with migration hints (#466).
- **Hex literals under `::decimal` / `::bigint` reject** with `CXER0109`
  (base-10 value types; previously stored `'0x2a'` verbatim). The whole
  ascription family coerces from the ORIGINAL source token in both engines —
  `[hash::bytes 0x3a7bd3e2]` no longer int-coerces (and 8-byte hex no longer
  silently clamps to i64-max) (#457 #466).
- **Program mode gains the `name::T=value` attribute-ascription production**
  (lexicon [L50] parity with the data reading); glued `name@attr` tails on
  rooted paths are a targeted parse error pointing at the spec'd `/@attr`
  spelling (#466 #472).
- **CXPath predicate sublanguage retired (breaking; #110)** — `~` means
  "approximately" everywhere and every construct has ONE spelling: the
  XPath-parity infix predicates (`[@a=v]`, `!=`/`<`/`<=`/`>`/`>=`), paren
  function calls (`count(*)`, `last()`, `position()`, `name(args)` and
  `$f(x)` anywhere), infix `and`/`or`, `instance of`/`cast as`, infix
  `union`/`intersect`/`except`, and `||` are parse errors with prefix
  rewrite hints. Predicates are homoiconic CX code with FUSED brackets
  (`//user[= $_@id 991]`, `//u[$flagged $_]`, `//u[?match $_ …]`); the
  operator-free notation atoms (`[N]`, `[@name]`, `[@!name]`, `[name]`)
  stay. Set operators became reserved prefix heads valid in every
  expression position (`[union a b]` / `[intersect a b]` / `[except a b]`).
  Missing-attribute reads yield absence per code.md §6.2 O4 (never crash;
  comparisons with absence are false; reads through `[err]` propagate the
  err). Migration: `cx fmt --migrate-predicates -w FILE...` (fail-closed,
  island-aware for `.cxd`/`.md`); the full repo was swept. The ft query
  model moved to a canonical `[query …]` element with `[$ft:parse-query]`
  as the only string-format consumer (#111).
- **Store scheme cutover (breaking)** — the non-canonical `cxpack://` /
  `cxobj://` scheme tokens are retired: bare `file://` is the universal
  subtree model, `document+<substrate>://` the document model, and
  `?encoding=pack|object-per-key` selects the framing. Stores reopen
  self-describing from the on-disk marker; a URI contradicting the on-disk
  form is a hard CXER1120 (#129).
- `CX_HTTP_WORKERS` → `CX_HTTP_N` (deprecated alias kept) (#97).
- Honest labels: `[?bulkhead]` is marked experimental; `[?timeout]` is
  documented as logical-clock (#96).
- xap.md state model resolved to snapshot-anchored event-sourcing
  (hybrid) (#35).
- Specs graduated to 03-approved: store.md (the faceted #129 surface), the
  gRPC interface, Tier-2 code identity, the store-management console; the
  Phase-2 wire canonical, CXER1709/1710, and capabilities scope
  reconciled (#182 #203 #204 #205 #214 #215 #216).

### Fixed

- Floats obey the numeric truthiness rule everywhere (cxdm.md §6 rule 2 —
  value ≠ 0): `[?if 0.98 …]` no longer silently takes the else branch. The
  shared `[?if]` / `[?match]`-guard / `[$not]`/`[$and]`/`[$or]` /
  filter-predicate EBV site treated every float as falsy (#382). The
  `not()` truthiness enumeration in code.md now names floats explicitly.
- CXPath predicates no longer keep elements whose tested attribute is
  ABSENT: `//pair[$_@score]` read the absence marker as a truthy named
  element instead of the empty sequence (#384).
- One EBV authority for every boolean position (#383, owner ruling: the
  cxdm.md EBV table wins wholesale over code.md's old not() prose row). A
  present named element is truthy by presence — `[?if [flag]]` and the
  `[?if //flag]` existence idiom hold for empty marker elements — and a
  singleton sequence wrapper recurses into its item, so `[?if (0)]` is
  falsy like `[?if 0]`. Bare `[not x]` and `[$not x]` (which disagreed on
  empty named elements) now share one EBV fn and agree by construction;
  containers keep the empty-is-falsy convention (`[]` / `{}`); truthiness
  now also reads through `[?meta]` in `$`-head/guard positions (D5).
- An Iterator in a boolean position raises a loud, catchable `CXER0100`
  instead of reading silently falsy (#388, owner ruling): EBV never forces
  a lazy stream — network-backed source kinds would block or perform I/O
  inside a condition — so `[?if [$range 1 *] …]` now errors with guidance
  to force explicitly (`[take]` / `[$count]` / a `[?for]` bound) and
  `[?fallback]` catches it. Finite `[$range lo hi]` stays an eager
  Sequence with ordinary sequence EBV. cxdm.md's EBV table and the
  code.md `not()` row both state the rule.
- A space-separated atom after a path step no longer folds into a phantom
  QName attribute name (`[= $e@kind :active]` misread as attribute
  `kind:active` → CXER0100): PROGRAM-mode QName folding now requires byte
  adjacency, matching DATA mode's in-name scan (grammar [131b], lexicon
  [L11]). Attribute reads and `@attr=$k` pattern captures yield the
  attribute's **typed** value per cxdm.md §2.4 — `kind=:active` reads back
  `:active`, never the string `'active'`.
- Deep NON-tail eval recursion never SIGSEGVs: a per-thread native-stack
  watermark raises the catchable `CXER0272 E_STACK_EXHAUSTED` with ~1 MiB of
  headroom left (worker threads guarded with their own bounds; tail calls
  stay trampolined), and the per-level C-stack footprint dropped ~16% (#319).
- The V fork's `return f()!` lowering forwards the callee's result directly
  when the result types match — the three dead `_result_T` stack temporaries
  plus payload-sized compound literal per call site are gone compiler-wide,
  making PR #325's hand-rewritten bare-return idiom unnecessary (#327); the
  eval dispatch/tail resolvers look up `env.closures` through the fork's new
  by-ref `unsafe { m.value_ptr(k) }` map get instead of copying the
  ~450-500 B Closure into an option temp per lookup — tail loop ~1.2% /
  dispatch ~0.7% faster, 15% less at the lookup seam itself (#342).
- `v test` works again inside the fork's `bench/parallel-alloc/` — the
  standalone RSS drivers moved into per-program subdirs so their module-main
  symbols no longer collide with the dir's test builds (#337).
- `cx fmt` no longer destroys program files on save (#118).
- Element-construction attribute values that cannot round-trip fail loud
  (CXER0100) instead of silently dropping; a bare URL attribute value in a
  program fails with a quote-the-value hint.
- Program-shaped resources fail loud on program-parse failure — no silent
  data echo.
- Verifiable credentials survive serialization round-trips — offline VC
  portability (verify + revocation checks) was broken.
- Store fail-open paths closed: CX-map open opts (e.g. `encrypt-key-id`) are
  honored instead of silently dropped, and the deployment host surfaces
  apply errors (#259); remote alias ops refuse with CXER1709 (#271).
- `cxstore file://` append-only index kills the O(n²) persist; a `[par]`
  shared store handle raises a clean error (#74).
- Nested user-def calls apply in argument position (#59); infix `=` in
  `[where]` fails loud — no silent data-fallback (#18).
- Playground examples run clean, enforced by a drift gate (#92).
- Deployment-host fixes surfaced by the first field consumer, including
  `pkg-install` enable merging into an existing same-name deployment row.

### Tooling & internal

- The vcx test gate builds with `-usecache` (~1.5× faster, 2.4× less
  compile), with deterministic `$embed_file` resolution and embedded-asset
  cache invalidation (#151).
- Release automation publishes the public binary release with a flat,
  stable-named asset; install docs point at the current repo home.

## [0.12.0] — 2026-06-22

The reliability release. Authoritative release-surface document:
[`RELEASE_NOTES_v0.12.0.md`](RELEASE_NOTES_v0.12.0.md). One breaking change
(block comments unified on `[; … ]`); everything else is backward-compatible.

### Reliability — concurrency & memory

- **Tail-call optimization** — trampolined tail self/closure calls run in O(1)
  native stack; loop-shaped recursion no longer SIGSEGVs (#60).
- **Cooperative-safepoint STW is the default `-gc e` collector** — multi-reactor
  HTTP (`CX_HTTP_WORKERS>1`) and concurrent `[?worker]` threads are sound by
  construction; revert with `-d vgc_legacy_stw` (#63 / #58).
- HTTP reactor heap bounded by a heap-growth collect (#57); HTTP serves
  multi-reactor by default (`min(4, cores)`), tunable via
  `CX_HTTP_WORKERS=N|max|1`.
- Streaming `data-bin` writes bounded under `-gc e` (#52); `[?for]` no longer
  deep-copies the shared closures table per item (#62).
- Concurrent `[?worker]` threads behind `CX_WORKER_THREADS` (#58).

### Changed

- **Block comments are `[; … ]` only** — `[- … -]` / `[-- … --]` retired as
  comments; `[- a b]` is always subtraction (breaking; migration in the
  release notes).
- `cx <file>` renders every top-level form, not just the last (#16).
- `--allow-net` no longer bypasses the §4.5 SSRF deny-set; only `--allow-all`
  does (#47).

### Added

- `cx-stdlib/strings` `to-number` / `to-int` / `to-float` — locale-free
  string→number parsing, absence `()` on non-numeric input (#54).
- Concurrent SSE push on the `serve` path — topic pub/sub (#28).
- `cx -` (stdin) and `cx -e EXPR` (inline) evaluation.
- `tools/vgc-debug/` precise-GC debugging toolkit (#70).

### Versioning (#67)

- `VERSION` is the enforced single source of truth: every surface derives or is
  stamped from it; `check-version-consistency` scans `vcx/`, `spec/`,
  `docs-src/`, `stdlib/`, `tooling/` and fails on a stray `vX.Y.Z`.

### Fixed

- Silent-wrong / data-loss: idiv/mod/div reject bigint+decimal (#38); JSON/YAML
  `:table` emit projects rows (#10); `[?for]` over a collection-valued map
  member iterates members (#21).
- Fail-loud: `[?def]` body errors surface (#46); set-deadline/set-opt reject
  std-streams (#29); accept-iter surfaces a non-responding handler (#23);
  read-all/read-line/line-iter honor the read-deadline (#56); zero-arg def is
  callable (#55); bareword recursive def dispatches (#53).
- Lossless YAML (#4) and TOML (#5) import.
- Pure-data resource self-evaluates (#11); HTTP waits for the full POST body
  (#48); `[?select]` diagram arrows (#27); `cx:parse` single-root navigable
  (#39); `[where]` infix error points at the prefix form (#18); `cx-v` package
  ships transport/+x/ and builds with clang (#15).

## [0.11.0] — 2026-06-18

The agentic-substrate release. Authoritative release-surface document:
[`RELEASE_NOTES_v0.11.0.md`](RELEASE_NOTES_v0.11.0.md). Backward-compatible.
(Changelog entries for 0.9.0–0.10.1 live in their `RELEASE_NOTES_v*.md`.)

### Added

- **`cx-x/` agentic tier** — the Runnable convention + combinators
  (`cx-x/run`), an LLM provider (`cx-x/llm`), MCP client + server
  (`cx-x/mcp`, `cx-x/mcp-server`), and A2A (`cx-x/a2a`, `cx-x/a2a-xap`:
  tasks→journal, messages→bus, DID/VC auth).
- **Stdlib modules** — `did` (`did:key` + `did:web`, base58btc), `vc`
  (verifiable credentials) + `session/attach-did`, `jsonrpc` (JSON-RPC 2.0),
  `jsonschema` (JSON Schema 2020-12, MCP subset).
- **XAP** — real authz-backed PEP; feature augmentation/overlay composition
  + coordination channel; XSP frame codec; DID/VC identity for all actors.

### Changed

- **Uniform lexical scoping (#19 / #22)** — callables resolve free names in
  their defining scope (imported module siblings call each other; `[?const]`
  in a `[?def]` body dereferences).
- **CX decoupled from the V fork** — transport vendored into `vcx/transport/`,
  dormant scope-region path retired; the patched-V fork is now CX-free
  (Bucket-1 only). No runtime-behavior change. See
  [`spec/03-approved/process/v-dependency-management.md`](spec/03-approved/process/v-dependency-management.md).

### Fixed

- **#45** — escaping/nested closures keep their environment (zero-arg def,
  module def, and re-capture cases).
- **#20** — module loader ignores `[?lib]`/`[?def]` inside `#` comments.
- **#42** — `cx fmt` accepts operator-head expressions.
- **#39** — namespaced `[$<codec>:parse]` / `:emit` accepted.
- **XAP** — `emit` routes by intent verb; `[?for]` view-closures survive loop scope.

## [0.8.0] — 2026-06-09

The "data + code" unification release. CXPath becomes a first-class
value kind; `[?match]` learns multi-arm dispatch; `[?modify]` introduces
pure-functional updates with structural sharing; a module system with
bundled stdlib lands; atom joins the scalar kinds. v0.7.6 was an
internal design pass (never released); its scope merged into v0.8.0.
Tier-1 bindings narrow to V / Python / Go / Rust under a two-layer
contract ([`spec/03-approved/misc/bindings.md`](spec/03-approved/misc/bindings.md)). Authoritative
release-surface document: [`RELEASE_NOTES_v0.8.0.md`](RELEASE_NOTES_v0.8.0.md).
Live gate state was tracked in `spec/v0_8_0_status.md` (retired with the spec-tree reorg).

### Added

- **CXPath as first-class value kind** — all 12 XPath 3.1 axes, `//` /
  `/` step prefixes, `@name` attribute selector, `[expr]` general
  predicates with `$_` / `$_position` / `$_last` context bindings,
  `:bind NAME` peer-modifier on path steps.
- **`[?match]` multi-arm dispatch** — heterogeneous arms (`:case` /
  `:when` / `:else`); first-match-wins; scalar literal + `_` wildcard
  patterns.
- **`[?modify]` pure-functional updates** — CXPath focus + 11-action
  vocabulary (`:set`, `:delete`, `:using`, `:rename`, `:set-attr`,
  `:delete-attr`, `:append`, `:prepend`, `:insert-before`,
  `:insert-after`, `:replace`); pipeline-composable via `|`; structural
  sharing (`< 1 KB` new heap per matched node on a 10 MB document).
- **Module system** — `[?def]` module-level functions (no closure / no
  overload / order-independent), `[?lib]` module loading (file /
  registered / HTTPS resolvers), `cx.lock` lockfile (SHA-384 / SHA-512
  SRI integrity, HTTPS-only transport), `[?const]` module-level
  constants, `:scope public` / `:scope private` visibility.
- **Bundled `cx-stdlib`** — 14 sub-packages: strings / json / http /
  re / time / math / io / bytes / format / path / log / hash / env /
  test. [`spec/03-approved/std-lib/`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/README.md).
- **Atom scalar kind** — `:NAME` literals with type-strict
  name-equality and a disjoint hash domain.
- **`[expr]` general predicate body** + `:pure` / `:impure` modifier
  algebra (sound-but-incomplete inference; closed-list builtin
  classification).
- **Playground Tree View + Graph View** — ERD for data sources, CFG
  for code sources; per-pane toggle; bidirectional selection bridge
  via byte-offset `loc`.
- **`cx_code_diagram`** (Mermaid emit, ERD-or-CFG auto-detect) +
  **`cx_code_tree`** (JSON with `loc` byte offsets) C ABI exports.
- **`cast()` generic builtin** + **`exists()`** in [`spec/03-approved/core/code.md` §6.5](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/core/code.md).
- **ast_bin v8 wire format** with PathNode kind discriminator `0x13`
  (cap bit 36).
- **42 §11.6 release gates** — 16 v0.7.6 carryover + 14 new for the
  CXPath / `[?match]` / `[?modify]` / module-system surface + 12 new
  for the playground views.

### Changed

- **Internal `programs` → `code` rename** — `spec/programs.md` →
  `spec/code.md`; `vcx/programs/` → `vcx/code/`; `cx_program_eval*` →
  `cx_code_eval*`; `_cx_program_*` wasm exports → `_cx_code_*`;
  `in_cxl:` fixture header → `in_code:`.
- **Tier-1 bindings narrowed** to V / Python / Go / Rust under a
  two-layer contract (Layer 1 canonical 16 methods; Layer 2 host
  idiom packs).
- **Cap bits 31 + 32 re-purposed** — gate-17-era framings never
  shipped per backlog `d-2026-05-22-04`; now `cx_code_diagram` + `cx_code_tree`
  for the playground views.

### Removed

- **`[?find]` directive** — replaced by `[?for]` (pattern-generator
  form) and CXPath value-kind `//path`.
- **v0.7.0-era CXL POC evaluator surface** — `cx:` module, `log:`
  module, `inspect:`, `[?cx use-module=...]`, `[?cx pure-only]`.
- **v0.7.0-era `cx_eval_cxl_*` C ABI symbols.**
- **Six archived bindings** — TypeScript / Java / C# / Ruby / Kotlin /
  Swift moved to `lang/_archived/`. Restoration is post-v0.8.0.

### Migration

See [`RELEASE_NOTES_v0.8.0.md`](RELEASE_NOTES_v0.8.0.md) for the
breaking-change table. The mechanical renames (`programs → code`,
`cxdb → cxcol`, `cx_program_* → cx_code_*`) were applied across the
codebase as part of this release.

## [0.7.6] — in development on `v0.7.6-dev` (CX code — the headline release)

As of 2026-05-20, v0.7.6 ships **CX code** — a unified
pattern/query/transform language with full integration capabilities
(visualization, resilience, services, concurrency, async). CX code
replaces cxpath and cxquery; both are removed from the codebase as
part of this release.

This supersedes the v0.7.0 "CX is one language" scope —
the full XQuery 4.0 evaluator surface and the "v0.7.0 ships the
complete evaluator" goal. The v0.7.0–v0.7.5 line is **frozen as
proof-of-concept** — see the marker at the top of [0.7.0] below. The
v0.7.0 cxpath/cxquery implementation was incomplete, with falsified
tests (passed by reduction) and partial specs. Users who need
production-ready query/transform begin at v0.7.6.

Authoritative design reference:
`spec/audits/code_design_v1.md` (audit doc, since retired)
(20 cxpath/cxquery → CX code side-by-side examples + complete §11
integration-capability specs). Normative spec
(`spec/code.md`) is in progress and is a §11.6 release gate.

### Added

**Core CX program surface** — patterns as literal CX with `$bindings`;
Scala-style for-yield comprehension; `[?find]` / `[?match]` /
`[?for]` / `[?if]` / `[?let]` / `[?fn]` / `[?def]` / `[?try]` /
`[?pipe]` directives; `|` pipe sugar; three path sigils `/` `@` `.`;
errors as `[err …]` CX values with `?` / `!` postfix; `:par` /
`[?par-map]` / `[?par-reduce]` parallelism.

**§11.1 Visualization commitment** — every directive renders to a
sequence/activity diagram per fixed rendering rules. `cx diagram`
CLI emits SVG/PNG/Mermaid; `<cx-diagram>` web component embeds in
docs/playgrounds; LSP CodeLens integration via the CX language
server.

**§11.2 Resilience directives** — `[?retry]` (with constant /
linear / exponential / fibonacci backoff and none / full / equal /
decorrelated jitter), `[?timeout]`, `[?circuit-breaker]`,
`[?fallback]`, `[?rate-limit]`, `[?bulkhead]`. Composable. Errors
in the `cx-err:CXER0140–CXER0159` range (error-namespace amendment
2026-05-21).

**§11.3 Services and clients** — `[?service :on http :port N]` with
`[resource :METHOD PATH]` children; `[?http-client :target URL]`
for outbound. Full HTTP/1.1 + HTTP/2 + TLS + streaming + multipart
+ WebSocket upgrade. Service / client error codes in the
`cx-err:CXER0160–CXER0199` range.

**§11.4 Concurrency** — `[?worker]`, `[?channel]`, `[?send]`,
`[?receive]`, `[?try-send]`, `[?try-receive]`, `[?close]`,
`[?select]`. CSP-style. FIFO per-pair ordering, locked close/drain
semantics. Channel / worker error codes in the
`cx-err:CXER0200–CXER0239` range.

**§11.5 Async / await** — `[?async]` returns `[future …]`;
`[?await]` / `[?await-all]` / `[?await-any]` / `[?await-race]`
barriers; `[?cancel]` with cooperative-cancellation contract;
`[?check-cancel]` for hot loops. Async error codes in the
`cx-err:CXER0240–CXER0279` range.

**Error code namespace expansion** — amended 2026-05-21
to reserve `cx-err:CXER0100–CXER0299` for Program runtime errors,
assigned by subsystem.

### Removed

- **cxpath** and **cxquery** implementations deleted from `vcx/`
  (replaced by CX code in `vcx/code/`).
- **XQuery 4.0 / XPath 4.0 parity scope** retired as part of the
  CX-code unification superseding the v0.7.0 scope.
- `spec/cxpath.md` and `spec/xquery_40_parity.md` retained as
  historical artifacts; `spec/code.md` is the normative spec going
  forward.

### Release gates

v0.7.6 cannot tag until all sixteen §11.6 conformance gates pass
across four categories (spec completeness, test coverage,
implementation completeness, performance floors). No exceptions, no
partial-ship fallback.

---

## [0.7.5] — 2026-05 (tagged, **proof-of-concept**)
## [0.7.0] — POC, superseded 2026-05-20

> **Status note (2026-05-20).** Everything in the [0.7.0] section
> below shipped through v0.7.5 as **proof-of-concept**. The CX code
> language work it describes (cxpath / cxquery / XQuery 4.0 parity)
> was structurally incomplete: specs carried TBD markers in
> normative positions, tests passed by reduction (covering only the
> implemented subset), and `cx:merge` shipped with material defects.
> With the CX-code unification, the entire query/transform surface is
> being replaced by CX code in
> v0.7.6. Users coming to CX for production query/transform begin
> there. Other v0.7.x deliverables (WASM build,
> `cx:`/`log:` modules) ship through their own
> trajectories and are not subject to the POC marker.

In the original v0.7.0 "CX is one language" framing,
v0.7.0 was the single-cut release that takes the
cx evaluator from the CX code 1.0 floor (v0.6.0) to **XQuery 4.0 /
XPath 4.0 parity**. That framing is now superseded.

### Added

**XQuery 4.0 expression surface (A row):**
- **`?let`** — let-binding directives in positional and labeled forms.
- **`?fn`** — inline function-value literals with closure capture.
- **`?focus`** — sugar for `[?fn :params [_] :body …]` (focus
  functions / XPath 4.0 §4.5.6.1).
- **`?match`** — pattern matching on value / type / wildcard.
- **`?try` with multi-catch** — `[?try [body, [pat1, h1], …]]` with
  literal / prefix-glob (`FOAR*`) / wildcard patterns; `err-code`,
  `err-description`, `err-value` bind in the matched handler.
- **`?fn-ref [name, arity]`** — named function references (XQuery
  3.0 §3.1.6).
- **`?partial [f, args…]`** — partial application supporting
  left-curry and middle-position `[?_]` placeholders.
- **`?str-template`** + **`?str`** — XPath 4.0 string templates and
  string constructor (directive forms).
- **FLWOR clauses on `?for`:** `:let`, `:where`, `:count`, `:while`,
  `:order-by`, `:group-by`. New `?for-tumbling` and `?for-sliding`
  windowing directives.
- **`?node-is` / `?node-before` / `?node-after`** — XPath 4.0
  §4.10.3 node comparisons.

**CXPath surface (B row):**
- **Full XPath 1.0 axis set** — `parent::`, `ancestor::`,
  `ancestor-or-self::`, `following-sibling::`, `preceding-sibling::`,
  `following::`, `preceding::`, `descendant-or-self::`, `self::`,
  plus the `..` abbreviated parent shortcut.

**Operator-token surface:**
- `xs |> f` (pipeline), `xs => f()` (arrow), `xs ! f` (simple-map),
  `'a' || 'b'` (string concat), `1 to N` (range).

**Standard fn library (C row):**
- 21 ISO-8601-backed date/time functions (current-date / time /
  dateTime, year/month/day/hours/minutes/seconds accessors,
  format-date / format-time / format-dateTime with a `YYYY MM DD
  HH mm ss` picture subset).
- Regex trio (`matches`, `tokenize`, `regex-replace`) routed through
  the libcx-vendored RE2 shim.
- Higher-order additions (`for-each-pair`, `scan-left`,
  `function-arity`, `function-name`, `function-lookup`,
  `function-identity`).
- SequenceType + casting (`instance-of`, `cast-as`, `castable-as`,
  `treat-as`, `intersect`, `except`, `otherwise`).
- JSON / XML serialize-parse (`parse-json`, `serialize-json`,
  `serialize-xml`, `parse-xml`).
- QName helpers (`prefix-from-QName`, `local-name-from-QName`,
  `namespace-uri-from-QName`).
- `doc` / `doc-available` I/O primitives.

**Map / Array runtime values (D row):**
- First-class `map:` / `array:` namespaces with the XPath 3.1
  function surface.

**Streaming evaluator (Y row):**
- `cx_eval_streaming` replaces the v0.6.0 W012 stub — pull-based
  incremental emit with a write-callback.
- Host-idiomatic streaming wrappers in Python, Go, Rust, and TypeScript.

**`cx:lang` formalization (Z row):**
- Inherited-scope resolution per `spec/i18n.md §1.3`. Every Element
  exposes the resolved BCP 47 tag via `.lang()` (V / Python / Go /
  Rust / TypeScript).

**HTMX examples (J row):**
- Five worked examples under `examples/htmx/` —
  click-to-edit, active-search, click-to-load, inline-validation,
  modal-dialog.

**Attribute-value interpolation (J0):**
- `attr=[?=expr]` parses as a single token; multiple interpolations
  per attribute are supported.

**Parquet (X row):**
- Read/write bridges in Python (`cxlib.parquet`), Go
  (`cxlib.ParquetWriteFile` / `ParquetReadFile`), and Rust
  (`cxlib::parquet::{write_file, read_file}`) per the
  no-Parquet-in-libcx policy.

**Conformance suite (L row):**
- `conformance/eval.txt` grows from 28 to 54 fixtures covering the
  v0.7.0 evaluator additions.
- Python / Go / Rust binding-side conformance runners consume the
  canonical `conformance/data_bin_arrow.txt` (14/14 each).

**Operational artifacts:**
- `scripts/reproduce_release.sh` + `docs/reproducible_builds.md`
  (BB row).
- `scripts/fuzz_cx.py` + `docs/fuzzing.md` (CC row).

### Changed

- **C ABI rename** (G row): `cx_eval_cxl` → `cx_eval`,
  `cx_eval_cxl_with_len` → `cx_eval_with_len`,
  `cx_eval_cxl_streaming` → `cx_eval_streaming`.
- **`cx-version` attribute** → **`cx-eval-version`** with the
  former accepted as a deprecated alias.
- **Spec / file renames** (F row): `spec/code.md` → `spec/eval.md`,
  `examples/cx/` → `examples/cx/`, `conformance/code.txt` →
  `conformance/eval.txt`.
- **CX-database direction record** renamed from
  `cxdb-as-database-direction` to `cx-database-direction`. The `cxdb` /
  `.cxdb` binary file format keeps its name; the deferred engine
  direction is now called "CX database".
- **Active-binding set** (D4 / H row): cut from 9 to 5 — V, Python,
  Go, Rust, TypeScript. The five frozen bindings live under
  `lang/<name>/frozen/`.
- **Strict xs: constructor parse** (U8): `xs:integer`,
  `xs:double`, `xs:decimal`, `xs:float`, `xs:nonNegativeInteger`,
  `xs:positiveInteger`, and `cast-as` now raise `cx-err:FORG0001`
  on unparseable string inputs. Pre-v0.7.0 they silently coerced
  to 0/0.0. Callers depending on the old fallback must add a
  `[?try]` wrapper or a `[?castable-as]` guard. Numeric-input
  truncation (`xs:integer(1.7) → 1`) is unchanged per
  XPath §19.1.2.

### Removed

- The W012 `cx_eval_streaming` stub is gone — replaced by the real
  streaming implementation.

### Documentation

- v0.7.0 status tracker (since deleted) — per-row tracker for
  the 22-row v0.7.0 scope (A through CC).
- `spec/xquery_40_parity.md` — per-feature inventory of the
  XQuery 4.0 surface vs cx's coverage.
- `spec/abi.md §2.11` — Arrow C Data Interface version-targeting
  policy (W8).
- `docs/reproducible_builds.md`, `docs/fuzzing.md`.

## [0.6.1] — in development

### Added
- **`cx_eval_cxl` wired into all 10 bindings** — Python, Go, Rust, Ruby, Java, Kotlin, C#, Swift gained idiomatic `eval_cxl` / `EvalCXL` wrappers (TypeScript and V already had it). program evaluation is now reachable from every binding.
- **CX code quickstart block** in all 9 per-binding READMEs — same fleet/svc example across languages.
- **`cx eval -e <expr> -d <data>`** — inline expression and inline data flags for one-liner program evaluation without files.

### Fixed
- **Parser preserves `#` line comments + block comments with commas/apostrophes** — array-literal misrouting at `[-` / `[!` / `[|` / `[#` brackets fixed; line-comment text now round-trips through `cx fmt`.
- **`tools/release-verify.sh`** — restored doc-presence checks for `RELEASE_PROCESS.md` / `EVALUATION_EXPERIENCE.md`, and fixed over-escaped `\.claude/`/`\.cache/` grep exclusions in working-tree-clean check.

## [0.6.0] — 2026-05 (planned)

The **API/format-stability boundary**. From 0.6.0 onward through
1.0, no breaking changes to the public surface (C ABI, binding APIs,
wire formats, spec-normative grammar).

### Added
- **17-member Public Table API** — shipping in all 10 bindings (V native, V-cffi, Python, Go, Rust, Java, TypeScript, C#, Kotlin, Swift, Ruby).
- **Collection literals** — first-class `seq[T]`, `arr[T]`, `map[K, V]` with cross-emitter parity.
- **`cx table` CLI subcommand** ( §D1) — `info` / `dump` / `load` verbs.
- **`cx demo` subcommand** — self-contained 60s-tier showcase per the evaluation-experience checklist.
- **`cx scaffold <kind>` subcommand** — typed, commented skeletons for config / data / doc / log / table.
- **CSV / TSV / PSV via `--csv` / `--tsv` / `--psv` CLI flags** — delimited conversion now CLI-accessible (was C-ABI-only).
- **Streaming-write event API** (capability bit 27) — Tier 1 + Tier 2 + CX/XML emits.
- **Schema validator** — 20/20 spec rules complete on Tier 1 (V core + Python + Go).
- **CX code 1.0 evaluator** (V reference; per-binding native rollout deferred to v0.7.0).
- **Parameterized templates** — `?def name :params [a b] :body ...`.
- **`the evaluation-experience checklist`** — friction-budget gate with 10 hard-fail conditions and 10 time-horizon checkpoints (10s → 1yr+).
- **CI matrix** (`.github/workflows/ci.yml`) — macOS-14 + ubuntu-22.04/24.04 × 10 bindings.
- **Release tooling** in `tools/` — bump-version, release-verify, smoke-eval, verify-* scripts.

### Changed
- **`columns` → `cols` rename** across the Table API surface.
- **`select` → `select_cols`** rename across bindings (avoids LINQ / Enumerable conflicts in .NET / Ruby; uniform for consistency).
- Migration docs restructured: per-version under `docs/migrations/` (tree since retired; migration notes live in the release-notes files) with an index README.
- Private docs (`CONTEXT.md`, `community/`) moved to [`docs/internal/`](https://github.com/cx-home/cx-decisions/blob/main/docs/internal/); simplifies `.publishignore`.
- Internal grammar revisions during this cycle (v3.3 → v3.4 → v3.5 → v3.6) are now hidden from user-facing docs; users observe only the v0.5 → v0.6.0 transition.

### Fixed
- All five 2026-05 binding-audit findings (CB-1..CB-5) closed at V core and across all 9 FFI bindings; see the 2026-05 binding audit.
- Rust binding SIGABRT under Boehm GC threading — `cx_init` / `cx_thread_register` / `cx_thread_unregister` C ABI symbols added (cap bit 26).
- Parser quote+bracket fix — body-text tokenizer is now quote- and bracket-aware; closes the last two carried parser limits.

### Migration
- See the v0.5→v0.6 migration guide (since retired; see `RELEASE_NOTES_v0.6.0.md`) for the full upgrade guide.
- BREAKING: leading-zero integers are now strings (`02134` is a string, not int 2134).
- BREAKING: binding `loads()` / `dumps()` preserve integer/float distinction via CXDB v1 (was JSON-coerced in v0.5).

[Unreleased]: https://github.com/cx-home/cx/compare/v0.17.0...HEAD
[0.17.0]: https://github.com/cx-home/cx/compare/v0.16.0...v0.17.0
[0.16.0]: https://github.com/cx-home/cx/compare/v0.15.0...v0.16.0
[0.15.0]: https://github.com/cx-home/cx/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/cx-home/cx/compare/v0.13.0...v0.14.0
[0.13.0]: https://github.com/cx-home/cx/compare/v0.12.0...v0.13.0
[0.6.0]: https://github.com/cx-home/cx/releases/tag/v0.6.0

# `cx-stdlib/perf` — what a body costs, in counts

```cx
[module-meta name=perf ring=1 tier=C status=current]
```

**Status:** Current — piece P1 of https://github.com/cx-home/cx-private/issues/2126 (PATTERNS-2126
part 3, the checks that fail a merge). Normative reference for the `cx-stdlib/perf` sub-package.

---

## §1. Scope

`cx-stdlib/perf` answers what a body costs as counts, never as a time. The growth check (a verb at
n, 2n and 4n) and the budget check (a verb on a fixed input against its recorded row) judge these
counts inside a merge, on whatever box the merge runs on and at whatever load, so each judged count
reads the same on every run of the same body. A time, which a loaded box moves, is
`cx-stdlib/prof` (prof.md).

## §2. Surface

```
[?def count scope=public impure [returns element] ($body::any) ...]
```

`[$perf:count [?fn () …]]` applies the body once, with no arguments, and answers

```
[perf-count steps=N bytes=N flushes=N writes=N refusals=N
            refusals-native=N refusals-column=N refusals-tree=N instructions=N
  [value <the body's answer>]]
```

| Attribute | What it counts | Read |
|---|---|---|
| `steps` | interpreter steps: evaluator node entries while the body runs | exact |
| `bytes` | bytes allocated on the calling thread while the body runs | within 1 % run to run |
| `flushes` | durable flushes the platform made (a journal sync, an fsync) | exact |
| `writes` | write calls the platform made | exact |
| `refusals-native`, `refusals-column`, `refusals-tree` | refusals of a fast path: a native def that declined, the column engine, the tree lane | exact |
| `refusals` | their sum | exact |
| `instructions` | processor instructions: macOS the process's (`proc_pid_rusage`), Linux the thread's (`perf_event_open`, user space); absent where the system gives none | recorded, not judged |

- **Steps are the reference evaluator's.** For the body's extent the count arms the evaluation
  budget (code.md §9.4) with no limit, and an armed budget runs the reference evaluator: the
  compiled, kernel and native tiers stand aside. A tier's choice moves with its warm-up (the kernel
  takes a def after its first runs) and with the box (the native tier needs a C compiler), so a
  count taken with them on would not read the same on every run and every box. `bytes` are the
  reference evaluator's for the same reason. A count under a budget already armed (an outer count,
  a pushdown evaluation) reads that budget's steps, and its limits stay in force.
- **Counts nest**: an inner count's steps, bytes and the rest are inside the outer count's.
- **Flushes, writes and refusals** are counted where the platform makes them (the hooks
  `perf_note_flush`, `perf_note_write`, `perf_note_refusal` of `vcx/code/stdlib_perf.v`), process
  wide, while any count is open.
- A body that answers an err: the count answers that err. A `$body` that is not callable, or a call
  with other than one argument: `CXER0100`.
- In process; no capability.

### §2.1 `growth` — how a body's counts grow with its input (check A)

```
[?def growth scope=public impure [returns element] ($body::any $n::int) ...]
```

`[$perf:growth [?fn ($n) …] n]` applies the body to n, 2n and 4n (the number of items it is to
work on). Each size is applied once to warm — a def's first call fills its caches — and then counted
with `count`. It answers

```
[perf-growth pass=BOOL n=N bound=2.2 growth=R worst=NAME steps=R bytes=R flushes=R
  [perf-count …] [perf-count …] [perf-count …]]
```

- `steps`, `bytes` and `flushes` are each count's growth: the larger of its two doublings (the
  read at 2n over the read at n, the read at 4n over the read at 2n). A zero read divides as one,
  and two zero reads grow 1, so a body that never flushes reads `flushes=1`.
- `growth` is the largest of the three and `worst` names it (`steps`, `bytes`, `flushes`, in that
  order on a tie). `pass` is `growth <= 2.2`: a count that grows by more than 2.2x for 2x items
  fails. The bound is PATTERNS-2126's (https://github.com/cx-home/cx-private/issues/2126).
- The three `perf-count` children are the judged reads at n, 2n and 4n, in that order.
- A body that answers an err, warm or counted: `growth` answers that err. `n` below 1: `CXER0100`.

## §3. Cost when no count is open

None on the evaluator's path: the step count is the evaluation budget's, which every evaluator
step tests already; each hook tests one word before it counts.

# `cx flow` — the local profile, end to end

Two runnable scenarios. Each is a directory with a `run.sh` and an
`expected.txt`; the grader runs the driver from inside its directory and
compares its whole output, exit codes included, against the recorded
transcript.

```sh
cd examples/platform/flow/checkout && CX=cx sh run.sh
```

| Scenario | What it shows | Commands |
| -------- | ------------- | -------- |
| [`checkout/`](checkout/) | A three-step checkout with a real data dependency between steps, its refusal at the pivot, and the argument refusal that never reaches an act | `flow validate`, `flow diagram`, `flow run --ephemeral` |
| [`simulate/`](simulate/) | The same document driven by a table of ANSWERS instead of by acts — including the awkward answer | `flow simulate` |

Nothing here binds a port or writes a store. `--ephemeral` is a `mem://`
journal: process-lifetime, nothing persists, no `--allow-write`. `validate`,
`diagram` and `simulate` need no journal at all.

One grant IS typed, and it is the env program's own read: both scenarios import
their acts with a path-form `[?lib]` (`'./orders.cx'`,
`'../checkout/orders.cx'`), and reading a module off disk charges `read`, judged
by the granted roots (#1539, RULED: 1061-a (5)). So each flow command that
passes `--env` also passes `--allow-read=.` (or `..` for the sibling), scoped to
the example directory and nothing wider — the caller types the grant, as 1061-a
requires, and nothing is implicit. `flow diagram` opens no `--env` and takes no
grant; `simulate`'s third command deliberately passes no `--env` and takes none
either, which is the point it makes.

## The three files a flow needs, and why they are three

- **The DOCUMENT** (`checkout.flow.cx`) is data — a closed vocabulary, no
  `[?lib]` of its own (`spec/03-approved/platform/flow.md` §2.1). It names
  each act by qualified name and nothing else. Its content address does not
  depend on which environment runs it, which is exactly why the same bytes
  serve the run, the simulation and the diagram in these two scenarios.
- **The ACTS** (`orders.cx`) are ordinary command `[?def]`s.
- **The ENV program** (`checkout.env.cx`) is the module tree the document's
  acts resolve through, named on the command line by `--env`
  (`flow.md` §4.1). Its `[?lib … as=orders]` import is what makes the acts
  `orders/<def>`. It is an ordinary program: `cx checkout.env.cx` prints its
  own inventory.

A **relative `[?lib]` path resolves against the working directory**, not
against the file that writes it — which is why every `run.sh` here runs from
its own directory and why `simulate/` carries its own env program pointing
at `../checkout/orders.cx`.

## Three things these transcripts pin that are easy to get wrong

**`--actor` is passed explicitly.** The run id is the content address over
(the document, the actor, the `[args …]` record) — derived, never random.
The default actor is `principal:<the OS user>`, so leaving it out would make
the id, and this transcript, differ per machine. Pinning it turns the
derived id into an assertion.

**A flow with no pivot must be fully compensable.** `validate` refuses a
document whose pre-pivot step names a command with no `[compensates]`
pairing (`cx-err:CXER4954`) — the pairing lives on the command def, never on
the step. `checkout`'s first step is its irreversible point and says
`pivot=true`; everything after it is forward-only (§4.7).

**An act's refusal is a value, and the record decides.** The refusing run
lands its `[err …]` inside the failing step's own `[result …]`, marks the
later steps `:waiting`, gives the run a status, and exits 1. A value that
fails the document's own `[args …]` declaration is refused earlier still —
`cx-err:CXER4965`, before any act runs. Note the asymmetry the simulate
transcript shows: a *simulation* of a run that compensated exits **0**,
because the simulation itself succeeded; it is the `run` of a failing flow
that exits 1.

## The acts are pure commands, and that is a declaration

Each act is `pure` with an **empty** `[effects]` clause. `[effects]` is what
makes a def a command — the unit `--env` collects — and an empty effect set
is the honest declaration for an act that only computes. It is also what
lets these scenarios run with no grant at all.

`pure` with a **non-empty** `[effects]` is a static contract violation
(`cx-err:CXER0239`). An act that reserves stock or charges a card is
`impure [effects [write]]` and is denied at its own effect point without its
grant — same shape, different declaration.

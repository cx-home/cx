# XAP — a feature deployment that composes

One runnable scenario, and one kit run by hand.

```sh
cd examples/platform/xap/storefront && CX=cx sh run.sh
```

| Scenario | What it shows |
| -------- | ------------- |
| [`storefront/`](storefront/) | A whole instance as `cx xap init` writes it — two base features, a composite that joins them, the wiring document and a surface — passing the compose gate and the surface check with nothing fixed up |
| [`push-kit/`](push-kit/) | A served page for live Web Push deliveries by hand (xap.md §29): the subscription flow, a Send button, and the fabric consumer that delivers it — not a graded transcript; its README has the steps |

## The claim this scenario holds

Every file in `storefront/` except `run.sh` and `expected.txt` was written by

```sh
cx xap init storefront --dir storefront
```

and **nothing was edited afterwards**. So the transcript is an assertion
about the scaffold, not about a hand-tuned instance: the generated tree
composes green as generated. A change to the composer, to the grammar join,
or to surface derivation that breaks that moves this transcript, and the
grader says so.

The feature and noun names in the generated tree (`thing`, `owner`) are the
scaffold's placeholders. They are deliberately left alone here — renaming
them would make this a scenario about a hand-written instance instead.

## What the compose report actually asserts

The report is not a boolean. Read it left to right:

- `[gate [compose-report ok=true]]` — the composition gate passed.
- `[grammar verbs=6 nouns=3 hash=…]` — the joined grammar, with its content
  address. Two features' grammars joined into one vocabulary; the hash is
  what a later run compares against.
- `[resolution …]` — bare-term resolution, including the cases that must
  FAIL: a term two features both own is ambiguous (`cx-err:CXER4871`) and
  names its candidates, and an unknown term refuses (`cx-err:CXER4872`).
  A composer that resolved either silently would be the bug.
- `[no-silent-rebinding …]` — the same term resolves to one owner while
  only one feature is enabled, and becomes ambiguous the moment a second
  claimant is enabled. Enabling a feature may not silently move an existing
  binding.

`cx xap check-surface` is the second gate: the surface derived from the
enabled features against the surface document. It exits 1 on any problem,
so a green line is a check and not a print.

## The dial is at its floor, and that is the default

The wiring document declares the agent with `dial=floor`: it may observe and
propose and may never commit an act. Raising it is one explicit, revocable
delegation. The instance's own `[requirements]` row states that as a `must`
with its acceptance test, which is where a reader should look first.

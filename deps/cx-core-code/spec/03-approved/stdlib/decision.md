# `cx-stdlib/decision` — decision tables as data

```cx
[module-meta name=decision ring=1 tier=A status=current]
```

**Status:** Current — the named landing of the workflow design (#789, RULED:
WF-13 (a); `flow.md` §4.14): "a decision table is a CX document evaluated by a
PURE stdlib function — never flow syntax". Created for cx-private#1266 under
**RULED: 1266-a** (`ledger/rulings_2026_09_17_integrator_decisions.md`).

Normative reference for the `cx-stdlib/decision` sub-package.

---

## §1. Scope

A decision table maps a few typed inputs onto a few typed outputs through
ordered rules — the DMN decision table with the hit policies that are
decidable without an expression language. A flow uses one as a `[compute …]`
transform step whose recorded result the next `when=` guard reads
(`flow.md` §4.4a, §4.14); a feature uses it inside `apply`; an agent reads it
as data. It is pure and takes no capability. Decision graphs (a DRD) are a
flow of decision steps, not this module; FEEL and every other expression
language are out of scope.

## §2. The table

```cx
[decision name=discount hit=first
  [input name=tier type=string]
  [input name=amount type=int]
  [output name=pct type=int]
  [rule [when [tier eq='gold'] [amount ge=100]] [then pct=20]]
  [rule [when [tier [in 'gold' 'silver']]] [then pct=10]]
  [default pct=0]]
```

- `[decision]` carries `hit=` — `first`, `unique` or `collect`, written
  explicitly — and an optional `name=`; its children are `[input]`,
  `[output]`, `[rule]` and at most one `[default]`, nothing else.
- `[input name= type=]` and `[output name= type=]` declare at least one input
  and one output each, names unique; a type is `string`, `bool`, `int`,
  `decimal` or `float`. An `int` value fits a `decimal` or `float` declaration
  (exact widening); a decimal and a float never meet (`<` refuses them).
- `[rule [when …] [then …]]` — `[when]` holds one **condition element per
  constrained input**, named after it; an input the rule does not name is
  unconstrained, and a rule with no `[when]` matches every input. `[then]`
  gives **every** declared output as an attribute and nothing else.
- A condition is the **closed form**: `eq=`, `lt=`, `le=`, `gt=`, `ge=` on the
  condition element, one `[in v1 v2 …]` child, or `any=true` alone. Several
  tests on one element are a conjunction (`[amount gt=0 le=30]` is a range).
  The order tests take `int`, `decimal` and `float` inputs only. Attributes
  are scalar-only (code.md §6.4.1), which is why membership is a child.
- `[default …]` has the shape of a `[then]`.

The table is a value like any document: content-addressed, so the run that
used a decision cites its version by hash.

## §3. Surface

```cx
[?def decide   scope=public pure [returns any] ($table::element $inputs::map) …]
[?def validate scope=public pure [returns any] ($table::element) …]
```

- `decide` — `$inputs` is a map holding every declared input under its name,
  of its declared type, and no other key. A rule **matches** when every
  condition it carries holds. The answer is the **output record**, the map
  `{output: value …}` in declaration order:
  - `hit=first` — the first matching rule's record;
  - `hit=unique` — the one matching rule's record; two or more matching
    refuse `E_DECISION_NOT_UNIQUE`, naming the rules and the inputs;
  - `hit=collect` — the **array** of every matching rule's record, in rule
    order.
  When no rule matches, the `[default]` answers (under `collect`, as the one
  member of the array); with no default, `first` and `unique` refuse
  `E_DECISION_NO_MATCH` naming the inputs, and `collect` answers `[]`. A
  problem is a reported value — the four-channel model — never `null`.
- `validate` — the table, unchanged, when it is sound; otherwise one refusal
  `E_DECISION_INVALID` whose message names **every** problem it finds, so an
  author fixes a table in one pass:
  - **shape** — the element, `hit=`, the children, the declarations, each
    rule's `[when]`/`[then]`, a condition naming no declared input, an input
    tested twice in one rule, an unknown test, `any=` that is not `any=true`
    alone, a condition testing nothing;
  - **type** — a condition value, an `[in …]` member or an output value of the
    wrong type, an order test on a `string` or `bool` input;
  - **overlap** — under `unique`, two rules that one input matches both, with
    that input as the witness;
  - **gap** — under `first` or `unique` with no `[default]`, an input no rule
    matches, as the witness.

  The overlap and gap checks are exact. Every condition cuts its input at the
  values the table names, so one witness per cell decides them: each named
  value, a value between two neighbours (the next integer for an `int`, the
  midpoint for a `decimal` or `float`), one below the least and one above the
  greatest; a `string` input's named values and one string none of them is
  (`(any other)` in a message); both `bool`s. The cells of all inputs
  multiply; a table cutting more than 20000 cases is refused as too wide to
  check, by name. `decide` checks the shape and the inputs on every call; the
  overlap and gap checks are `validate`'s, at authoring time.

An `[err]` operand is the answer, unchanged (§9.2 of code.md).

## §4. Errors

| Code | When |
|---|---|
| `CXER0100` `E_DECISION_INVALID` | `validate`: any shape, type, overlap or gap problem (§3); `decide`: any shape or type problem |
| `CXER0100` `E_DECISION_INPUT` | `decide`: an input missing, undeclared, or not of its declared type |
| `CXER0100` `E_DECISION_NO_MATCH` | `decide` under `first` / `unique`: no rule matches and the table has no `[default]` |
| `CXER0100` `E_DECISION_NOT_UNIQUE` | `decide` under `unique`: two or more rules match |

## §5. Rendering

A table renders through `diagram` as a table — a named flag of 1266-a, not
yet landed: until it does, `[$cx:canonical $table]` is the readable form.

## §6. Conformance

`conformance/stdlib/decision.cxd` (`decision-001` through `decision-012`: the
hit-policy triple, the no-match refusal, overlap and gap, the type and shape
refusals, the input refusals, the exact numeric partition; the fn-doc examples
of `stdlib/decision.cx` are rows there verbatim). The flow case whose guard
reads a decision result lives in `cx-platform-flow`'s corpus.

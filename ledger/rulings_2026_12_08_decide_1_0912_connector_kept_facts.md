# Dispatcher decision 2026-12-08 09:12 ET: what a connector handle keeps between calls, and the kept page loop's gate

**Status: RULED (dispatcher, DECIDE-1, 2026-12-08 09:12 ET).** It accepts
design-conn58a's DESIGN of 08:54 ET for
https://github.com/cx-home/cx-platform-connector/issues/58 (the kept page loop,
issuecomment-7519144079) as the direction. It answers that design's BAR-ASK and
DECIDE-ASK and one ask of pc47-p1xi (08:55 ET). Entered by design-connector45k,
the connector judge, because the ruling names the connector judge (then
design-connector45j) as the writer of the spec and its `.req`.

## The ruling, as written in the claims file

Transcribed from `STREAMS/state/claims.txt`, the line that begins
`RULING (DISPATCHER, DECIDE-1) 09:12 ET 12-08`:

"(1) its BAR-ASK: the kit bar '<= 0.5 M instructions a page above the raw loop'
is graded on a kit that carries core 371 P1 / P2; until then the connector
slices gate on today's core at <= 1.5 M a page AND <= 40 def calls a page.
(2) its DECIDE-ASK: connector.md §3.1 gains the paragraph on what a handle may
keep per (gateway, verb) — only what open fixed; never a credential value, a
token, a link's lifetime, an instant, a budget window, a count; authorize,
confine, the windows and the directives run every call and every page — spec
first, by design-connector45j (.req), cited by P1's tests. (3) pc47-p1xi 08:55:
a trunk guard of a JUDGED item (no build: one 'cx corpus' of connector.cxd,
~10 min, ~7 GB) may run on box-2 WITHOUT a build slot, ONE at a time, each with
a claims line 'TRUNK-GUARD <agent> START / END'; two judged items share ONE
guard of the stacked tip. This amends my 08:07 order (1) for trunk guards only.
Reasons: the count of calls does not move with the core; the spec states the
guarantee the tests pin; a guard is not a build."

A later ruling reads item (1): RULING (DISPATCHER, DECIDE-1) 10:50 ET 12-08 —
the 1.5 M gate is read as the DESIGN's harness reads it (`run.sh`, GC on), not
with the collector deferred.

## The measurement it rests on

design-conn58a measured a kind=http cursor walk page (walk-only, box-2, by path,
core 41d5f2c, `CX_NATIVE=0`, instructions retired):
- the kit did 6.7 M instructions of work a page above a 2.57 M raw loop,
  because every page derived again what `open` fixed (66 attribute reads, 16
  kind-key calls, 7 session-token calls, about 240 def calls a page);
- a prototype that keeps those facts and still evaluates every per-page check
  read 1.4 M a page; with every check removed, 0.45 M.

The 0.5 M bar is not reachable on today's core by the connector alone, hence
item (1)'s interim gate.

## What is decided

1. **The gate (item 1).** Until a kit carries core 371 P1 / P2, a connector
   slice of the kept page loop passes at <= 1.5 M instructions a page above the
   raw loop AND <= 40 private def calls a page. The 0.5 M bar is graded on the
   kit that carries core 371's builtin route.
2. **The spec (item 2).** `cx-platform-connector`
   `spec/03-approved/platform/connector.md` §3.1 gains the paragraph "What a
   handle keeps between calls": per (gateway, verb), only what `open` fixed and
   no later step can change (the kind and adapter row, the verb's constant
   request parts, the header template naming a credential HANDLE, the send plan
   and envelope parameters, the bounds and limits, the keystore's declaration).
   A handle never keeps a credential value, a token, a link's or client's
   lifetime, an instant, a budget window or a count. Resolution of the
   credential, the budget and pacing windows, authorize and its mint or re-mint,
   the step-5 directives, the confinement of every next request and the record
   run on every call and every page, reading kept facts as operands and never
   kept answers. The text is cx-platform-connector commit 3209581 (spec only,
   +19 lines), on connector main since 74e8124 (ff 2026-12-08 09:56 ET).
3. **Trunk guards (item 3).** A trunk guard of a judged item runs on box-2
   without a build slot, one at a time, each bracketed by
   `TRUNK-GUARD <agent> START / END` claims lines.

## Where it is cited

- connector commit 3209581 (the paragraph itself) and the kept-loop tests that
  name it: `vcx/tests/connector_kept_walk_test.v`,
  `vcx/tests/connector_walk_budget_test.v` (header citation, commit 2ac745b),
  `vcx/tests/connector_kept_facts_test.v` (connector-58-kept-003, K's fields)
  and `vcx/tests/connector_auth_test.v` (f) (no token or credential value in a
  kept session token).
- connector.md is outside cx-private's `spec/`, so `spec-freeze-gate` does not
  read it; this page is the record the ruling's "(.req)" asks for.

## What it does not decide

- No issue closes on this page. https://github.com/cx-home/cx-platform-connector/issues/58
  closes on its graded Python row (time and peak memory, PERF-FIRST), not on
  the kit gate.
- The judge's reading of the paragraph against code already on the trunk
  (a kept publish [audit] row that carries the first call's `at=`, P3 cut 3) is
  a condition on that piece (claims, design-connector45k 2026-12-08), not a
  change to the ruling.

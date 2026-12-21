# RULED: 1170-h — pin-seq-let-bound-spine-fanout re-syncs to example 172's corrected bytes

**Ruling id:** 1170-h
**Date:** 2026-11-17
**Class:** DR-8 mini-ruling — GOLDEN MOVEMENT in `vcx/tests/testdata/code_diagram_golden/`
(cx-core-code). `vcx/tools/regen_code_diagram_golden/main.v` forbids regeneration "except under
a DR-8 mini-ruling recorded in the ledger BEFORE the bytes move". This file is that record, and it
lands with the moved bytes (core `pivots-seat/seq4-172` 69e940a0, carried by the pin that this
page's branch rides with).
**Status:** NOT a new design ruling. It is the mechanical consequence of `1170-d`
(`ledger/rulings_2026_09_08_seq4_pin_page_sync_1170.md`): the two SEQ-4 pins promise the page's
own bytes, and the SEQ-4 page-sync step in `scripts/check_code_diagram_fixtures.cx` refuses when
the page moves without them. Recorded by pivots-seat at the a35 dispatcher's direction (train 145's
read, 02:2x ET 11-17); it rules nothing beyond `1170-d`.

## What moved the page

cx-private 56f722b44 fixed a red of `verify-playground-examples` on the merged head 7053c6de9 itself:
example `172-seq-large-workers-with-backpressure` wrote a node-valued attribute
(`[processed value=[?receive from=$jobs]]`), which the `--ast` projection refuses (E211). The page now
carries the received value as a child, `[processed [?receive from=$jobs]]` — 645 bytes against the
pin's 651. Train 145's landing gate read `test-code-diagram` red on exactly that (SEQ-4 page-sync).

## What moves, and the read of each moved golden

| file | before | after |
|---|---|---|
| `pin-seq-let-bound-spine-fanout.source` | 651 B, `[processed value=[?receive from=$jobs]]` | 645 B, the page's bytes |
| `pin-seq-let-bound-spine-fanout.compact.golden` | `worker ->>+ results : [processed]` | `worker ->>+ results : [processed [?receive]]` |
| `pin-seq-let-bound-spine-fanout.full.golden` | same line | same change |
| `pin-seq-let-bound-spine-fanout.min.golden` | — | unchanged |

Read: the send's label now names the child the message carries, as the renderer labels every other
nested message; participants, activations, ordering and every other line are byte-equal. The pin
still pins the SEQ-4 shape (a let-bound spine with a fan-out worker), which is what it exists for.
The cascade pins (`pin-seq-let-cascade-*`) are exempt by id under `1170-d` and do not move.

The regen tool also rewrote four unrelated `.source` sidecars (cfg-008, cfg-010,
full-code-cfg-cross-def-call, pin-cfg-def-and-call) from drifted conformance text; those were
restored and are NOT part of this movement.

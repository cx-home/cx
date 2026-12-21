# Ruling 2026-11-12: the plan report names `:add`, `:sub`, `:filter`, `:map-build` and `:lookup` kernels (KNAME-1, KNAME-2, KNAME-3)

**Status: RULED (the owner; KNAME-1 relayed by box-2's core seat on cx-core-code#163, issuecomment-6824323034, 2026-11-12T13:01:22Z, "Owner's answer to box-1's question (08:0x ET)"; KNAME-2 relayed by the box-1 dispatcher in its window-6 message of 2026-11-12 (10:12 ET); recorded by the box-1 data-seat).** The questions were box-1's two DECISION-ASKs on cx-core-code#163: issuecomment-6815414538 (`:add` / `:sub`) and issuecomment-6822463243 (`:filter`). cx-core-code `spec/03-approved/stdlib/cx.md`'s plan-report kernel list ("One `[clause]` per clause") named `:mul` and no kernel for a binding whose outer operator is `+` or `-`, nor for a `[where]` run as a kernel, though cx-core-code main's `fused_sum_filter.v` already reported `kernel=:filter`.

> Owner's answer (via box-2's core seat, cx-core-code#163): the `:add` / `:sub` kernel names go into cx.md as named kernels. box-1's lever line can carry the spec sentence; box-2's core seat lands it with the next core line.

> Owner (via the box-1 dispatcher, window 6): `:add` / `:sub` AND `:filter` go into cx.md.

## KNAME-1 — `:add` and `:sub`

- cx.md's kernel list gains `:add` and `:sub`, beside `:mul`: a binding's sum or difference, named by its outer operator, on the decimal fixed point or the int.
- The fused grouping's gate that left a binding with an outer `+` or `-` to the walker goes (cx-core-code `vcx/code/fused_list.v`, `fl_plan`); the kernel already computed it. TPC-H q9's profit binding is the named consumer.

## KNAME-2 — `:filter`

- cx.md's kernel list gains `:filter`: a `[where]` over the source's fields, the rows it keeps chosen a chunk at a time.
- Main's `eval_sum_filter` (q6's filtered sum) and box-1's levers 1, 2 and 4 on #163 report it already; nothing in them changes.

Where it lands: cx-core-code branch `box-1/163-add-sub` (stacked on `box-1/163-group-where`) carries the cx.md sentence and the gate's removal, for box-2's core seat to land with the next core line; then the cx-private pin of cx-core-code that carries it.

Cites: cx-core-code#163.

## KNAME-3 — `:map-build` and `:lookup`

**Status: RULED (the owner, 2026-11-12 22:3x ET, relayed by the box-1 dispatcher: "Lever 5's lookup-map kernel names go into cx.md = yes"; recorded by the box-1 data-seat).** The question was box-1's DECISION-ASK on cx-core-code#163, issuecomment-6832950099 (corrected in issuecomment-6840886679), choice (a).

- cx.md's kernel list gains `:map-build`: a `[yield-map]` whose key is a field and whose value is `true`, a field or the record, written from the columns into the map.
- It gains `:lookup`: a `[where]` that is a `[$present [$map:get $M $r.F]]` of a map by a field, or its `[not …]`, the rows it keeps chosen a chunk at a time.
- They are lever 5's plan names, from cx-core-code `vcx/code/fused_map.v` and `vcx/code/fused_probe.v`. A lookup's plan no longer reads as the join (`:hash-build` / `:hash-join`) it replaces.

Where it lands: cx-core-code branch `box-1/163-lookup-maps` carries the cx.md sentence (6af9321b, on lever 5 and on `box-1/163-op-shadow`), for box-2's core seat to land; then the cx-private pin of cx-core-code that carries it.

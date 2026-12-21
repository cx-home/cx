# Ruling 2026-10-23: the idiom batch's seven spec questions (IDIOM-1)

**Status: RULED (the owner, via the integrator on STREAMS/state/claims.txt, RULING IDIOM-1 of 2026-10-23T01:30:30Z; recorded by core-code-epic).** The seven questions were the core-code-epic seat's ASK lines of 2026-10-23T00:36:07Z, 00:45:14Z, 00:46:55Z and 01:00:51Z, each with lettered options and a recommendation; the owner accepted the recommendation on all seven.

> RULING owner 2026-10-23T01:30:30Z (via integrator): IDIOM-1 — the seats' recommendations accepted: cx-core-code#181 (a) translate each follower's references by its offset, rewrite xlsx.md §4; #194 (a) keep int-when-it-fits, close as specified pointing at [cast … :bigint]; #202 (a) a collection hole renders its compact canonical image, rewrite code.md §8; #205 (a) $concat of arrays answers an array, sequences a sequence, rewrite §6.5; #199 (b) the reader accepts an expression head [[EXPR] ARG…]; #186 (a) a per-thread frame stack on walked [?def] calls answered by env:stack, measured on perf-pair before landing; #193 (a) refuse a multi-item sequence with CXER0100 and re-pin program-for-group-by-1869 on [$string [$first $group]]. Each spec rewrite lands in the same batch with its ledger record.

## IDIOM-1 — the seven decisions

- **cx-core-code#181 = (a).** A shared-formula follower (ECMA-376 Part 1 §18.3.1.40, `t="shared"`) reads the master's formula text translated to the follower's cell: every relative reference shifts by the follower's row and column offset from the master, absolute (`$`) parts unchanged. xlsx.md §4's sentence that a follower reads "the master's text otherwise" is rewritten.
- **cx-core-code#194 = (a).** math.md §4.4's "an integral result is an int when it fits int64 and a bigint otherwise" stands; #194 closes as specified, pointing at `[cast … :bigint]` for staying in the lane.
- **cx-core-code#202 = (a).** A `[?str]` hole whose value is a sequence, map or element renders the value's compact canonical image (code.md §8's CXER0100 sentence is rewritten; an err in a hole still answers as itself).
- **cx-core-code#205 = (a).** `$concat` over arrays answers an array, over sequences a sequence; code.md §6.5's `concat` row is rewritten.
- **cx-core-code#199 = (b).** The program reader accepts an expression head, `[[EXPR] ARG…]`: the head's value is applied to the arguments (cx-core-data's program reader; code.md §6.3).
- **cx-core-code#186 = (a).** A per-thread stack of `[frame fn= pos=]` values (debug.md §3's shape), pushed and popped on each walked `[?def]` call and answered by `env:stack`; compiled and native calls do not appear; measured on perf-pair before landing.
- **cx-core-code#193 = (a).** `[$string]` of a sequence of more than one item refuses with the §6.5 scalar-slot `CXER0100`; `program-for-group-by-1869` is re-pinned on `[$string [$first $group]]`.

Where it lands: the idiom batch's cx-core-code and cx-core-data commits, and the cx-private pin that cites this page.

Cites: cx-core-code#181, #186, #193, #194, #199, #202, #205.

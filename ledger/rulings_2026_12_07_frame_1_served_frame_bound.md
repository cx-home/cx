# Operator decision 2026-12-07 22:33 ET: the served fabric's daemon tells the client its frame bound — `[fabric-session]` gains `max-frame-bytes`

**Status: RULED (operator, 2026-12-07 22:33 ET, answering the fabric design seat's BAR-ASK of 22:21 ET on https://github.com/cx-home/cx-platform-fabric/issues/20, put to him by the dispatcher at 22:25 ET). FRAME-1 (a). The precedent for an additive item on this wire's session reply is POLL-1 (operator, 2026-12-07 20:58 ET).**

## The ruling, as written in the claims file

Transcribed from `STREAMS/state/claims.txt` (the line that begins `RULING (OPERATOR) 22:33 ET` of 2026-12-07), where the seats read it:

"FRAME-1 — asked 'the 16 MB message limit (https://github.com/cx-home/cx-platform-fabric/issues/20): a) the server tells the client its limit at connect, messages larger than 16 MB then work, one optional item in the protocol, recommended; b) the server refuses any message larger than 16 MB, no protocol change' he said 'a'. So FRAME-1 as design-fabric14b's BAR-ASK 22:21 (a) words it: [fabric-session] carries max-frame-bytes=N, additive (a peer that advertises none keeps 16 MiB), the client reads and sends within it; one xsp.md + fabric.md sentence."

The ask it answers, as the seat wrote it: the served fabric's frame bound is a 16 MiB constant in the client while the daemon's `[limits max-frame-bytes]` can be raised, so a daemon with a raised limit commits events that no client can read. (a) `[fabric-session …]` carries `max-frame-bytes=N`, and the client reads and sends within it; (b) no wire change: the daemon refuses at publish any event whose delivery frame would exceed 16 MiB, whatever its own limit.

## FRAME-1 (a) — `[fabric-session]` carries `max-frame-bytes=N`; the client reads and sends within it

What was measured before the ask (box-2, no induced load, the cx built from cx-platform-fabric 6d724b2; sweep-conn-a's programs `hx.sh` and `hx2.sh` under `STREAMS/state/measure/sweep-conn-a/`; https://github.com/cx-home/cx-platform-fabric/issues/20):

| the daemon's limit | what was published | what happened |
|---|---|---|
| default (16 MiB) | 17 MB or 20 MB, over `fabric-serve` | `CXER4930 connection lost (write)`; the handle is closed for every later verb; the daemon logs nothing (2 of 2 sizes) |
| `[limits max-frame-bytes=67108864]` | a 17 MB event between two small ones | the event is committed (seq 2); each consumer's receive hands seq 1 and its handle is closed, with no error; seq 2 and 3 are never delivered to the group (2 of 2 consumers) |

The embedded tier took 17, 40 and 70 MB. Two places in cx-platform-fabric (bf54790) produce this. The daemon's frame reader (`fs_read_frame_view`) treats a header above its bound as a closed socket. The client's bound is the constant `fab_remote_max_frame` (16 MiB), which governs every read, and no bound is checked before a send.

Decided:

- `[fabric-session …]` carries `max-frame-bytes=N`, the daemon's configured bound. It is an operational limit, the class xsp.md §5 (2) keeps post-attach, beside `pending-window` and `liveness-ms`.
- A client reads frames up to that bound, and refuses before sending a frame above it. The refusal is named and not retryable, and the connection and handle stay usable.
- It is additive: a daemon that advertises no `max-frame-bytes` is read as 16 MiB, the bound both ends kept before. Neither end refuses the other.
- The sentence moves in xsp.md §5 and fabric.md, in cx-platform-xsp and cx-platform-fabric, with its cases beside it. The cases are: a raised daemon limit with an event above 16 MiB delivered to every consumer, and a pre-§5 daemon with the client keeping 16 MiB.

Rejected: (b), a 16 MiB ceiling on every daemon whatever its configured limit. It is sound, but `[limits max-frame-bytes]` above 16 MiB would then buy nothing, and messages larger than 16 MB would not work on the served tier at all.

The named refusals that need no wire change go ahead beside this ruling, in slice S10 of https://github.com/cx-home/cx-platform-fabric/issues/20#issuecomment-7504631858: the daemon answers a frame above its bound with a named refusal before it closes, and the client refuses before sending.

This ruling closes nothing by itself. https://github.com/cx-home/cx-platform-fabric/issues/20 closes on its cases and on sweep-conn-a's two rows read 20 of 20. A commit that carries the change cites `RULED: FRAME-1`.

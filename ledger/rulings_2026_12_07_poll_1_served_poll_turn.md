# Operator decision 2026-12-07 20:58 ET: the served fabric's poll is one negotiated verb turn — the wire gains `poll`

**Status: RULED (operator, 2026-12-07 20:58 ET, answering the fabric design seat's BAR-ASK of 20:35 ET on https://github.com/cx-home/cx-platform-fabric/issues/14, put to him by the dispatcher at 20:40 ET). POLL-1 (a). The precedent for a new verb on this wire is UNSUB-1 (owner, 2026-10-04).**

## The ruling, as written in the claims file

Transcribed from `STREAMS/state/claims.txt` (the line that begins `RULING (OPERATOR) 20:58 ET` of 2026-12-07), where the seats read it:

"POLL-1 — asked (20:40, then in plain words 20:5x) 'to fix the served message service correctly the client must be able to say to the server: send me what you have, then answer — a new kind of request, poll; our rules need your approval for a new request in this protocol (you approved unsubscribe on 10-04): a) yes — the fix is finished tonight ~22:15, old clients and old servers continue to work; b) no — the defect stays and the release waits for a different fix' he said 'A'. So POLL-1 AS design-fabric14a's BAR-ASK 20:35 words it: the served tier's poll is one negotiated verb turn — feature poll in [fabric-session]; [poll sub=N] -> null, answered after a pump pass of that subscription that began after every earlier frame of the connection was applied; a client or daemon without the feature polls as before (xsp.md §5, fabric.md §19.1)."

The ask it answers, as the seat wrote it: the fix adds a verb to an approved wire, and the standing rule refuses a normative-spec change beside its implementation without a ruling recorded here first; (a) the owner rules POLL-1 and the fix lands citing it, or (b) no wire change in this release, and the two issues the fix closes stay open.

## POLL-1 (a) — the served tier's poll is one negotiated verb turn: `[poll sub=N]` answers after a pump pass of that subscription that began after every earlier frame of the connection was applied

What was measured before the ask (box-2, the cx built at cx-private 0a098553e with cx-platform-fabric d81720c, a `fabric-serve` daemon over a mem:// mount, pending window 32, no induced load; one program on one connection whose last call is a receive with no deadline; https://github.com/cx-home/cx-platform-fabric/issues/14 and https://github.com/cx-home/cx-platform-fabric/issues/15):

| the sequence before the poll | the poll read | owed (the same receive with a deadline, or the embedded tier) |
|---|---|---|
| publish 24 entries of about 190 KB, subscribe a group | 0, 3 of 3 | 24 |
| publish 40, subscribe a group, receive 32, ack 32 | 0, 3 of 3 | 8 |
| publish 24, observe with a window of 8, receive 8 | 0, 3 of 3 | 8 |
| subscribe a group, publish one entry of about 4 MB | 0, 3 of 3 | 1 |

The served poll read the socket with a first-byte budget of one millisecond and answered what had arrived; the daemon answers a subscribe, an ack and a publish before the delivery that turn makes due, and a credit frame has no answer at all. With small entries and an idle box the poll won that race; a merge gate lost it at load (https://github.com/cx-home/cx-platform-connector/issues/45: a drain that read `delivered=0` with `head=1`). Moving the subscribe's reply behind its events closed the first row and broke ten raw-wire cases that read the reply as the next frame after a subscribe, so the reply's place stays as it is.

Decided:

- `poll` is a feature a client offers and the daemon confirms in `[fabric-session]`, as `credit` is.
- `[poll sub=N]` → null. The daemon checks the subscription as `ack` does and answers after a pump pass of that subscription that began after every earlier frame of the connection was applied. Event frames of the subscription may precede the answer; what one pass makes deliverable is on the wire before it.
- A client that holds the feature makes one `poll` turn for a receive with no deadline whose `max` its buffer does not meet. A client or a daemon without the feature polls as before; neither refuses the other.
- The sentences move in xsp.md §5 and fabric.md §19.1 with their cases beside them, in cx-platform-fabric; both mixed pairings (a client without the feature against the new daemon, the new client against a daemon that does not confirm it) are cases.

Rejected: (b) no new verb in this release — every other fix that removes the window says something new on the wire as well (a count on the subscribe's reply closes the first row only and leaves the credit row with no reply to carry one), and a client-side wait is the race again with a longer clock.

It closes nothing by itself: https://github.com/cx-home/cx-platform-fabric/issues/14 closes on https://github.com/cx-home/cx-platform-connector/issues/45's read (the merge's `test-connector-real` three times alone and three times at load1 of 20 or more, rc 0), https://github.com/cx-home/cx-platform-fabric/issues/15 on its three rows read by poll. A commit that carries the change cites `RULED: POLL-1`.

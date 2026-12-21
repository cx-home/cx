# Operator decision 2026-11-22 10:24 ET: an io failure is classified by its errno; EMFILE gets its own code

**Status: RULED (operator, 2026-11-22 10:24 ET, answering the core seat's ask BAR-302 on https://github.com/cx-home/cx-core-code/issues/302). IOEMF-1.**

## The operator's words, verbatim

"a". The ask was: "cc#302: a named "too many open files" error code plus an OS catch-all, or the catch-all only?"

## IOEMF-1 — EMFILE / ENFILE answer CXER3413 E_IO_TOO_MANY_OPEN; every other unnamed errno answers CXER3414 E_IO_OS; nothing defaults to E_IO_NOT_FOUND

At its open-file limit, `[$io:open path "r"]` on a file that exists answered `CXER3401 E_IO_NOT_FOUND`. V's open message ("failed to open file") names no cause, and io_os_err matched only the text, so it fell through to its NOT_FOUND default. Decided:

- cx-stdlib/io classifies an OS failure by its errno (`err.code()`) as well as its text.
- EMFILE and ENFILE answer the new `CXER3413 E_IO_TOO_MANY_OPEN`. A program can act on it: close handles, or raise the limit with `[$process:set-limit :nofile …]`.
- Any errno that no io.md §5 code names answers the catch-all `CXER3414 E_IO_OS`, and its message carries the errno.
- No failure is answered as `CXER3401` unless its cause is a missing path.

io.md §5 gains the two rows, and §6 the fixture. Test-first: `vcx/code/io_os_err_code_test.v` (cx-core-code 1537b7cc, red; fix 2200e591). It closes on cx-core-code main under CLOSE-IN-REPO.

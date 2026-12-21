# CX Security — capability-based, deny-by-default

**Status:** Current. Capability-based security model for CX. The
`[?with-caps]` directive (registered in `code.md` §4.1) and the `E_CAP_DENIED`
error code (`CXER0271`) are admitted here and in `code.md`. The host bindings
are specified in their owning files: the `--allow-*` flags in `cli.md` §3.7, the
capability-set parameter + capability bit (38) in `abi.md`, and the §5 hardening
row in `process/threat-model.md`.

`E_CAP_DENIED` is `cx-err:CXER0271`, the next free slot in the designated
`CXER0270–0279` host-capability band (alongside `CXER0270`, the wasm wall-sleep
code).

## §1 Principle
A CX evaluation runs under an explicit **capability set**. **Deny-by-default:
no ambient authority.** Any operation with external effect requires the matching
capability; absent → `E_CAP_DENIED` (`cx-err:CXER0271`; no silent fallback). The
host (embedding app / CLI) grants the set at invocation; **a program can only
*narrow* its set, never widen it** (same invariant as the `cx:eval` library-set
rule M3). This turns the threat-model's *"capability separation is the caller's
responsibility"* into a runtime-enforced guarantee.

**Effect posture (normative; cross-ref `code.md` §9.0 / §6.5.1).** A computation's
*effect* is the set of capabilities it can exercise — **denied by default and
checked at every effect point** (`CXER0271`, §4). "This performs no external
effect" is therefore a property the runtime *enforces*, not a convention: by the
**effect-totality lemma** (`code.md` §6.5.1), a `pure` function (§6.5.x purity
checker) provably reaches no capability-gated effect point and so raises no
`CXER0271` under **any** capability set, including the empty set. Effect
conformance is enforced; type / `[returns T]` conformance is advisory
(`code.md` §12.2.5). This is the one axis the language guarantees rather than
hopes for.

## §2 Capability categories (the gated surfaces)
| Capability | Gates | Scoping |
|---|---|---|
| `read` | filesystem reads, `[?cx include]`, a path-form `[?lib]` read off disk | allowed path roots |
| `write` | filesystem writes | allowed path roots |
| `net` | HTTP client, service bind, network channels, `[?lib]` over https | allowed host:port / host globs |
| `env` | environment-variable reads | allowed names |
| `clock` | wall-clock reads / non-mock `[?sleep]` | — (else mock-only) |
| `random` | CSPRNG / OS entropy (`random/crypto-bytes`), and every draw from the process-global PRNG — the per-thread stream entropy-seeded at its first draw (`random/next-int`, `int-range`, `choose`, `shuffle`, …); a program-seeded generator (`random/from-seed` + the `-with` mirrors, `random/new` + the `gen-*` draws) and `random/seed` itself are ungated (GAPS-1; case random-077-every-global-draw-needs-grant, gap-117-prng-needs-grant) | — |
| `subprocess` | process spawn (`std-lib/process`) | allowed executables |
| `eval` | `cx:eval` (string) + `cx:eval-tree` / `[?eval]` (tree) dynamic evaluation | — |
| `secret-reveal` | declassify a secret value (`cxdm.md` §12) | — |
| `keychain` | reading an item of the OS keychain (`env.md` §3.6: macOS Keychain, the Linux Secret Service); not carried by `--allow-common` (cx-platform-secrets#2) | — |
| `ffi` | loading a shared library and calling native code in process (`std-lib/ffi`, cx-core-code#185); native code runs with the process's whole authority, outside every other capability, so the grant is the whole authority of the process; not carried by `--allow-common` or `--probe` | — |

**What a `read` / `write` path root MEANS (normative; RULED: 1061-a).** A root
is a directory-component **subtree** grant: a candidate is admitted iff its
canonical form IS the root or has the root as a directory-component prefix, so
`--allow-read=/data` admits `/data` and `/data/x` and refuses `/database`;
several roots union, a bare grant carries no root and stays unscoped exactly as
a bare `--allow-net` does, and v1 has no globs (C1 says roots). **Both sides
are reduced to one form:** a root is made absolute against the process working
directory when the grant is INSTALLED (so `--allow-read=.` is the working tree,
fixed at start-up) and a candidate against the working directory at the EFFECT
POINT; each then has two forms — its LEXICAL form (`.` / `..` components,
duplicate and trailing separators normalized as text) and its RESOLVED form,
the path the operating system acts on: the spelling walked component by
component in order as path resolution walks it, a symlink replaced by its
target (a dangling one too) before any `..` after it applies — so
`root/link/../w.txt` is the parent of link's TARGET, never `root` — and the
walk ending at the first component that does not exist, which with the rest is
appended as spelled, so a file about to be created under an existing directory
still canonicalizes; a walk through more symlinks than the kernel's own bound
lies under no root but `/`. A root's resolved form is taken when the grant is
INSTALLED, so retargeting a root that is a symlink widens nothing
(cx-core-code#49; `code_module_umbrella_test.v`'s `test_caps49_*`) — and the
comparison is byte-wise on those forms, with the
v1 **limitation** that case-insensitive and Unicode-normalizing filesystems are
not folded: two spellings of one EXISTING file meet at the on-disk spelling
through the real-path step, and a not-yet-existing entry is compared as spelled.
**Both forms must be admitted, and a root is judged in both of its own
spellings:** the lexically-normalized candidate must lie under a root as typed
OR under that root resolved, AND the candidate's resolved form must lie under
the root resolved — a root reached through a symlink therefore still admits its
own subtree, and so does a relative candidate joined to a working directory the
operating system hands back already resolved, while a symlink OUT of the
granted tree denies and a symlink INTO the tree from outside denies too —
the strictest of the three candidate policies, a stated property a later
decision may relax — and the check runs at path-resolution time immediately
before the open, inside the same primitive call, with no `O_NOFOLLOW`
descriptor discipline, so a path whose meaning changes between the check and
the open is the known gap (cx-home/cx-private#1540). **Write is asymmetric:** a
`write` root admits create, replace, truncate, append and remove of entries
whose canonical path lies under it, a primitive naming TWO paths (`rename`,
`copy`, `copy-tree`, `symlink`) is admitted only when EVERY argument is
admitted under the roots of the capability that argument's side charges — a
rename whose endpoints fall under two different write roots is admitted, one
with an endpoint outside every write root denies naming that endpoint, and a
`copy` or `copy-tree` charges `read` for its source (the source and every entry
`copy-tree` reads are judged under the read roots, the destination under the
write roots) *(RULED: STREAM-1; cx-core-code#55, `io-116`,
`io_link_verbs_caps_test.v`)* — and
`io-edit-file`, the one primitive charging both for ONE path, checks it against
BOTH root sets (and so does `io-update-file`, its shape). An io call whose path
is an ADDRESS of a remote scheme (`stdlib/io.md` "Addresses") charges `net` for
the address's host instead of `read` / `write` — a read grant alone never opens
a network door (cx-private#2125). A path outside the roots is the ordinary `E_CAP_DENIED`
(`cx-err:CXER0271`) naming the capability, the requested path in canonical
form (with the path it resolves to, when a symlink moves it), the roots in
force, and the fix. Every effect point that charges `read` or `write` for a
path is judged by the ONE admission function, never per verb — the path the
caller spelled and every path the primitive reaches through it: the entries
`walk` yields and `glob` matches, every entry `copy-tree` reads and writes, a
`symlink`'s relative target taken from the link's own directory (as the
operating system takes it), a verb that acts on a symlink AS a link (`remove`,
`rename`, `is-symlink`, `readlink`, the name `symlink` creates) judged on the
link's resolved directory plus its own name — the link is where the operating
system lands, so an in-root link that points out of the root is removed,
renamed and read as a link while reading through it refuses *(RULED:
STREAM-1; cx-core-code#55)*, and `process` capture files
(`code_module_umbrella_test.v`'s `test_caps49_*`, `stdlib_umbrella_test.v`'s
`test_process_capture_paths_are_judged_against_the_roots`). Scoping is enforced for `net`, `read`
and `write`; every other capability's `=RESOURCE` suffix is REFUSED at every
grant site rather than accepted and ignored (§3).

Pure computation, parsing, canonical emit, in-memory transforms need **no**
capability (consistent with the `pure` classifier — pure code is capability-free
by construction).

**The invocation's own standard streams are not the filesystem** (RULED:
1316-c2). Standard output (fd 1) is the invocation's ANSWER channel and
standard error (fd 2) its DIAGNOSTICS channel; writing a line to either is
gated by **no** capability. Writing to one's own stdout is the same effect as
returning a value, which every program already does ungated — so a gate there
buys no safety while forcing every long-running program to batch its output or
demand a whole-filesystem `write` grant. `write` gates the filesystem: named
paths, reachable by other principals, outliving the process. A standard stream
is none of those — it is the channel the caller is already reading, chosen by
the caller at the invocation site, exactly as the program `FILE` path is
supplied without a grant (the `argv` reasoning of `stdlib/env.md` §7, RULED:
PYE-3). Deny-by-default gates **ambient** authority; a program's own answer is
not ambient.

This is a property of the CHANNEL, not of a whole module: `std-lib/io`'s
handle-taking writers charge `write` as their §2.1 rows say, because a handle
may name a file. The capability-free line-outs are the ones that can only ever
reach their own stream — `env-write-line` (fd 1, `stdlib/env.md` §3.4),
`env-write-error-line` (fd 2, the same section; cx-core-code#201) and
the `log` module's emitters (fd 2, `stdlib/log.md`) — and they take no handle
argument, so which stream they reach is a property of the NAME and stays
statically readable.

**The audit channel (normative; RULED: 1422-a).** This section is the
capability CATEGORY table, and until 2026-09-12 it named no audit channel while
four other specifications cited one here by name. The channel is
**`cx-platform/audit`** (`platform/audit.md`): a structured, attributed,
append-only record — `[audit module= action= actor= authority= subject=
decision= at= [detail …]]` — written to the reserved `cx:audit` stream of a
`journal` the deployment binds at start-up. It is where a security-relevant
event goes when it must be readable next quarter: §4's grants and denials,
`platform/smtp.md` §6.2's and `platform/imap.md` §6.2's loud TLS opt-out,
`platform/authz.md`'s `[audit :required]` guardian clause, `platform/session.md`
§4.4's attach/detach, and sso's break-glass. **Audit is not a capability** — it
appears in no row above and charges nothing; the module's own effects are the
journal's backend's (`platform/audit.md` §10). With **no** binding installed the
record falls back to the effects-trace witness channel under an `audit:` prefix
(**RULED: 1085-c**), which is deliberately not a capability name and is not
durable, not attributed, not queryable and not retained — the fallback, never
the sink.

### §2.1 The closed effect-point table (normative; EV-EFFECT-SET)

Every capability-gated primitive, mapped to the capability it charges.
This table is the **normative closed set** (the stream-22 EV-EFFECT-SET
relocation: the table previously lived only as implementation data —
a clause checkable only against an implementation file violates the
clean-room bar). The implementation's alignment map
(`effect_alignment.v`) is a conformance **mirror** of this table; the
`check-effect-alignment` gate asserts spec ↔ implementation equality in
both directions, so neither can drift. Adding an effect point is a spec
change: a row lands here first. The same gate holds the table
**behaviourally** (cx-private#1841): every primitive in it, called by a
program granted NOTHING, answers `CXER0271` and no probe of it runs —
a primitive whose arguments must be well-formed before its effect point is
reached is probed with well-formed ones, and a primitive that looks up a
handle or a reference it could only have obtained under a grant checks the
capability before the lookup (`live-advance`). A table row whose
primitive answers anything but the denial with nothing granted is a sandbox
hole, and the gate names it (the process-global PRNG's draws were one —
cx-examples#60, closed by RULED: GAPS-1).

Scoping enforcement note (C1, coarse v1): the capability listed is the
boolean gate charged at the effect point; resource scoping is carried
per §2 and enforced per-domain as each lands. Three prims derive the
charged capability per call — `io-open` (from the requested mode:
read|write), `store-open` / `store-open-opts` (from the URL scheme +
mode: file:// ⇒ read|write, remote ⇒ net); they are listed under their
nominal capability. `io-copy` and `io-copy-tree` are listed under
`write` and also charge `read` for their source (cx-core-code#55). `io-edit-file` is a fourth shape: it is the one
primitive that requires BOTH `read` and `write` (it reads, replaces
exactly once, and writes back), and it self-guards on both at its
dispatch site rather than riding the read/write prim lists; it is listed
under `read` as its nominal capability.

| Effect-point primitive | Capability |
|---|---|
| `env-has-var` | `env` |
| `env-hostname` | `env` |
| `env-username` | `env` |
| `env-keychain-read` | `keychain` |
| `ffi-open` | `ffi` |
| `ffi-fn` | `ffi` |
| `ffi-call` | `ffi` |
| `env-var` | `env` |
| `env-var-bool` | `env` |
| `env-var-float` | `env` |
| `env-var-int` | `env` |
| `env-var-or-default` | `env` |
| `env-var-required` | `env` |
| `env-vars` | `env` |
| `locale-default-locale` | `env` |
| `env-cwd` | `read` |
| `env-executable-path` | `read` |
| `io-read-file` | `read` |
| `io-read-file-bytes` | `read` |
| `io-read-file-lines` | `read` |
| `io-read-all` | `read` |
| `io-read-all-bytes` | `read` |
| `io-read-bytes` | `read` |
| `io-read-line` | `read` |
| `io-line-iter` | `read` |
| `io-stat` | `read` |
| `io-exists` | `read` |
| `io-is-file` | `read` |
| `io-is-directory` | `read` |
| `io-is-symlink` | `read` |
| `io-is-eof` | `read` |
| `io-list-dir` | `read` |
| `io-glob` | `read` |
| `io-glob-iter` | `read` |
| `io-walk` | `read` |
| `io-readlink` | `read` |
| `io-size` | `read` |
| `io-created-time` | `read` |
| `io-modified-time` | `read` |
| `io-tell` | `read` |
| `io-seek` | `read` |
| `io-system-temp-dir` | `read` |
| `io-temp-dir` | `write` (it creates a directory, judged with the path it creates against the write roots — `io-113`, `io-114`; RULED: TMPW-1) |
| `io-watch` | `read` |
| `io-watch-next` | `read` |
| `io-open` | `read` (mode-derived: read\|write) |
| `io-open-with-opts` | `write` |
| `io-write-bytes` | `write` |
| `io-write-file` | `write` |
| `io-write-file-bytes` | `write` |
| `io-write-file-lines` | `write` |
| `io-write-line` | `write` |
| `io-write-string` | `write` |
| `io-append-file` | `write` |
| `io-append-file-bytes` | `write` |
| `io-make-dir` | `write` |
| `io-make-dirs` | `write` |
| `io-remove` | `write` |
| `io-remove-dir` | `write` |
| `io-remove-tree` | `write` |
| `io-rename` | `write` |
| `io-copy` | `write` |
| `io-copy-tree` | `write` |
| `io-symlink` | `write` |
| `io-lock` | `write` |
| `io-unlock` | `write` |
| `io-flush` | `write` |
| `io-truncate` | `write` |
| `io-temp-file` | `write` |
| `path-absolute` | `read` |
| `path-canonical` | `read` |
| `i18n-load-catalog` | `read` |
| `test-fixture-load` | `read` |
| `store-open` | `read` (url+mode-derived) |
| `store-open-opts` | `read` (url+mode-derived) |
| `time-now` | `clock` |
| `time-today` | `clock` |
| `time-instant-now` | `clock` |
| `time-monotonic-now` | `clock` |
| `time-utc-now` | `clock` |
| `time-system-timezone` | `clock` |
| `prof-now-ns` | `clock` |
| `prof-now-cpu-ns` | `clock` |
| `prof-trace` | `clock` |
| `prof-time-fn` | `clock` |
| `prof-time-and-trace` | `clock` |
| `mime-multipart-boundary` | `random` |
| `random-crypto-bytes` | `random` |
| `random-crypto-int` | `random` |
| `random-crypto-hex` | `random` |
| `random-crypto-base64-url` | `random` |
| `random-crypto-token-urlsafe` | `random` |
| `random-next-int` | `random` |
| `random-next-float` | `random` |
| `random-next-bool` | `random` |
| `random-int-range` | `random` |
| `random-float-range` | `random` |
| `random-shuffle` | `random` |
| `random-choose` | `random` |
| `random-sample` | `random` |
| `random-gaussian` | `random` |
| `random-exponential` | `random` |
| `random-poisson` | `random` |
| `random-choose-weighted` | `random` |
| `random-sample-weighted` | `random` |
| `random-next-floats` | `random` |
| `random-next-ints` | `random` |
| `uuid-v4` | `random` |
| `uuid-v4-bytes` | `random` |
| `uuid-v7` | `random` |
| `uuid-v7-bytes` | `random` |
| `crypto-aead-encrypt` | `random` |
| `crypto-ed25519-keypair` | `random` |
| `crypto-x25519-keypair` | `random` |
| `crypto-password-hash` | `random` |
| `crypto-rsa-encrypt` | `random` |
| `crypto-cbc-encrypt` | `random` |
| `crypto-jwks-fetch` | `net` |
| `openpgp-keys` | `clock` |
| `openpgp-verify` | `clock` |
| `openpgp-decrypt` | `clock` |
| `openpgp-encrypt` | `random` |
| `openpgp-sign` | `clock` |
| `oidc-begin` | `random` |
| `oidc-discover` | `net` |
| `oidc-complete` | `net` |
| `oidc-refresh` | `net` |
| `oidc-client-credentials` | `net` |
| `oidc-jwt-bearer` | `net` |
| `oidc-device-begin` | `net` |
| `oidc-device-poll` | `net` |
| `oidc-userinfo` | `net` |
| `http-get` | `net` |
| `http-post` | `net` |
| `http-put` | `net` |
| `http-del` | `net` |
| `http-patch` | `net` |
| `http-head` | `net` |
| `http-options` | `net` |
| `http-request` | `net` |
| `http-send` | `net` |
| `http-sse-connect` | `net` |
| `http-sse-events` | `net` |
| `http-ws-connect` | `net` |
| `http-ws-send` | `net` |
| `http-ws-messages` | `net` |
| `http-ws-ping` | `net` |
| `http-ws-close` | `net` |
| `http-ws-accept` | `net` |
| `http-serve` | `net` |
| `smtp-submit` | `net` |
| `smtp-connect` | `net` |
| `smtp-send` | `net` |
| `smtp-reset` | `net` |
| `smtp-quit` | `net` |
| `smtp-serve` | `net` |
| `smtp-listen` | `net` |
| `smtp-accept-iter` | `net` |
| `smtp-exchange-delivery` | `net` |
| `smtp-respond` | `net` |
| `smtp-stop` | `net` |
| `imap-connect` | `net` |
| `imap-logout` | `net` |
| `imap-list` | `net` |
| `imap-select` | `net` |
| `imap-unselect` | `net` |
| `imap-status` | `net` |
| `imap-create` | `net` |
| `imap-delete` | `net` |
| `imap-rename` | `net` |
| `imap-subscribe` | `net` |
| `imap-fetch` | `net` |
| `imap-search` | `net` |
| `imap-store` | `net` |
| `imap-copy` | `net` |
| `imap-move` | `net` |
| `imap-expunge` | `net` |
| `imap-append` | `net` |
| `imap-sync` | `net` |
| `imap-idle` | `net` |
| `imap-noop` | `net` |
| `imap-serve` | `net` |
| `imap-listen` | `net` |
| `imap-accept-iter` | `net` |
| `imap-exchange-op` | `net` |
| `imap-respond` | `net` |
| `imap-notify` | `net` |
| `imap-stop` | `net` |
| `http-listen` | `net` |
| `http-accept-iter` | `net` |
| `http-exchange-request` | `net` |
| `http-respond` | `net` |
| `http-stop` | `net` |
| `net-resolve` | `net` |
| `net-dial` | `net` |
| `net-dial-tcp` | `net` |
| `net-dial-tls` | `net` |
| `net-dial-udp` | `net` |
| `net-dial-dtls` | `net` |
| `net-dial-unix` | `net` |
| `net-listen` | `net` |
| `net-listen-tcp` | `net` |
| `net-listen-tls` | `net` |
| `net-listen-udp` | `net` |
| `net-listen-dtls` | `net` |
| `net-listen-unix` | `net` |
| `net-accept` | `net` |
| `net-accept-iter` | `net` |
| `net-read-bytes` | `net` |
| `net-read-exact` | `net` |
| `net-read-line` | `net` |
| `net-read-all` | `net` |
| `net-read-all-bytes` | `net` |
| `net-write-bytes` | `net` |
| `net-write-string` | `net` |
| `net-write-line` | `net` |
| `net-flush` | `net` |
| `net-is-eof` | `net` |
| `net-line-iter` | `net` |
| `net-chunk-iter` | `net` |
| `net-send-to` | `net` |
| `net-recv-from` | `net` |
| `net-send` | `net` |
| `net-recv` | `net` |
| `net-tls-wrap` | `net` |
| `net-tls-accept` | `net` |
| `net-peer-cert` | `net` |
| `net-tls-info` | `net` |
| `net-shutdown` | `net` |
| `net-set-deadline` | `net` |
| `net-set-opt` | `net` |
| `ftp-connect` | `net` |
| `ftp-exchange` | `net` |
| `ftp-starttls` | `net` |
| `ftp-login` | `net` |
| `ftp-established` | `net` |
| `ftp-close` | `net` |
| `ftp-data-dial` | `net` |
| `ftp-data-listen` | `net` |
| `ftp-data-accept` | `net` |
| `ftp-data-secure` | `net` |
| `ftp-data-read` | `net` |
| `ftp-data-write` | `net` |
| `ftp-data-close` | `net` |
| `ftp-test-server` | `net` |
| `ftp-test-server-stop` | `net` |
| `ftp-test-server-file` | `net` |
| `sftp-connect` | `net` |
| `sftp-auth` | `net` |
| `sftp-close` | `net` |
| `sftp-list` | `net` |
| `sftp-stat` | `net` |
| `sftp-get` | `net` |
| `sftp-put` | `net` |
| `sftp-rename` | `net` |
| `sftp-remove` | `net` |
| `sftp-mkdir` | `net` |
| `sftp-test-server` | `net` |
| `sftp-test-server-stop` | `net` |
| `sftp-test-server-file` | `net` |
| `s3-list` | `net` |
| `s3-stat` | `net` |
| `s3-get` | `net` |
| `s3-put` | `net` |
| `s3-rename` | `net` |
| `s3-delete` | `net` |
| `s3-mkdir` | `net` |
| `io-edit-file` | `read` |
| `io-update-file` | `read` |
| `prof-flamegraph-emit` | `write` |
| `mime-load-mime-types` | `read` |
| `csv-rows-header` | `read` |
| `csv-rows-step` | `read` |
| `csv-rows-iter` | `read` |
| `csv-rows-schema-iter` | `read` |
| `csv-rows-typed-iter` | `read` |
| `csv-write` | `write` |
| `table-parquet-write` | `write` |
| `xlsx-rows-iter` | `read` |
| `xlsx-writer` | `write` |
| `xlsx-write-sheet` | `write` |
| `xlsx-write-row` | `write` |
| `xlsx-finish` | `write` |
| `process-close` | `subprocess` |
| `process-kill` | `subprocess` |
| `process-kill-group` | `subprocess` |
| `process-limits` | `subprocess` |
| `process-pid` | `subprocess` |
| `process-pid-alive` | `subprocess` |
| `process-pid-command` | `subprocess` |
| `process-pipeline` | `subprocess` |
| `process-poll` | `subprocess` |
| `process-pty` | `subprocess` |
| `process-rss` | `subprocess` |
| `process-run` | `subprocess` |
| `process-send-signal` | `subprocess` |
| `process-set-limit` | `subprocess` |
| `process-set-window-size` | `subprocess` |
| `process-spawn` | `subprocess` |
| `process-spawn-pty` | `subprocess` |
| `process-stderr` | `subprocess` |
| `process-stdin` | `subprocess` |
| `process-stdout` | `subprocess` |
| `process-terminate` | `subprocess` |
| `process-usage` | `subprocess` |
| `process-wait` | `subprocess` |
| `process-wait-timeout` | `subprocess` |
| `process-window-size` | `subprocess` |
| `live-changes-since` | `eval` |
| `live-observe` | `eval` |
| `live-materialize` | `eval` |
| `live-advance` | `eval` |
| `live-adapt-watch` | `write` |

The impure-WITHOUT-capability exception table (state-bearing PRNG, mock
clock, ambient process basics, capability introspection, impl-pending
bare names) is the other half of the §6.5.1 alignment invariant and
lives in `code.md` §6.5.1 — an entry there is deliberately absent here.

**`[effects]` declarations check against this table's capability column
(commands and effects, stream 6 — L110).** A `[?def]` carrying an
`[effects …]` clause is a **command**; its declared capability names
MUST come from the closed §2 eleven-name list (`cmd-005`) (an unknown name is the
fail-closed `E_CAP_UNKNOWN`, `cx-err:CXER0274` — the same refusal the
grant surface gives a typo'd grant, and for the same reason). At
runtime the declaration acts as a `[?with-caps]`-like NARROWING: for
the command body's dynamic extent the active set is the intersection of
the caller's grant with the declared set, so an effect point outside
the declaration raises `E_CAP_DENIED` (`cx-err:CXER0271`) at the effect
point — **checked and enforced, never advisory**. `pure` plus a
non-empty `[effects]` is the static contradiction
`E_COMMAND_CONTRACT` (`cx-err:CXER0239`) by the §6.5.1 effect-totality
theorem. The full clause grammar and static rules live in `code.md`
§12.2.7.

## §3 Granting + narrowing
- **CLI (deny-by-default):** `cx --allow-read --allow-net=api.example.com:443 --allow-env FILE` (flags bind BEFORE the file; everything after `FILE` is the program's argv, so `cx FILE --allow-read` grants nothing and fails closed — with one stderr line naming the misplacement, unless the program's `[argspec]` declares that argument: `misc/cli.md` §3.7, RULED: OL-10). No `--allow-*` ⇒ empty set (pure-only). `--allow-all` is an explicit opt-out for trusted local use. Resource scoping is enforced for `--allow-net` (host:port), `--allow-read=PATH` and `--allow-write=PATH` (path roots, §2 — repeatable, unioned, RULED: 1061-a); a resource suffix on any OTHER capability (`--allow-env=NAME`, `--allow-subprocess=EXE`, …) is REFUSED at startup rather than silently widened, because ignoring it would grant BLANKET authority behind a spelling that reads as a narrowing. `--probe` is the one preset: it expands to `--allow-read=. --allow-clock` (`misc/cli.md` §1, RULED: CXF-6).
- **Embedding / ABI:** the host passes a capability set to `cx_code_eval`/`cx:eval`; defaults to empty.
- **Manifest declaration:** `cx.pkg` MAY declare the capabilities a module *requests* (`[capabilities [net api.example.com:443] [env …]]`); the host reviews/grants — a module never self-grants.
- **In-program narrowing:** `[?with-caps [deny net] [deny subprocess] BODY]` drops capabilities for `BODY`'s dynamic extent (narrow-only; a `deny` cannot be undone inside `BODY`). Run untrusted sub-computations with a reduced set. Grammar `[167]`: ≥1 `[deny CAP (resource)?]` clause + one body expr; a malformed shape is `CXER0100`, and a denied effect at the effect point raises `CXER0271` (§4).
- **What the optional resource on a `[deny …]` means.** A bare `[deny CAP]` drops the whole capability. `[deny CAP RESOURCE]` drops it only for the named resource, leaving the rest of the grant intact — so `[?with-caps [deny net "a.example:443"] BODY]` lets `BODY` reach every host the process was granted EXCEPT `a.example:443`, which refuses `CXER0271` naming the host. The resource is matched by the SAME rule the corresponding grant scope uses, so a deny and a grant can never disagree about what one spec covers: for `net` that is the `--allow-net=host[:port]` form — exact host, or a leading `*.suffix` glob, and a spec with no port matches every port. A scoped `net` deny refuses BEFORE name resolution and again on each resolved address, so a name cannot be rebound onto a denied address. Scoped denies ACCUMULATE across nested `[?with-caps]` (narrow-only), and a scoped deny never re-grants a capability the enclosing set lacks. A scoped `net` deny narrows the THREAD that evaluates the `[?with-caps]` and every thread its body spawns — a `[?worker]`, an `[?async]` future, `[par]` workers, a scheduler task, and a `sched` timer armed inside it, whose callback fires under the narrowing it was armed under — never the process: a narrowing on one thread neither denies a host to a body it does not enclose nor is dropped when another thread's narrowing ends. This is what makes the per-feature reach of a co-tenant host (`xap_feature_distribution_market.md` §6.3, RULED: CK-10) hold under concurrent requests *(RULED: STREAM-1, cx-private#747; `program-caps-747-scoped-net-deny-follows-the-threads-a-body-spawns`)*.
- **A scoped deny is never weaker than a bare one.** A resource-scoped DENY is matched for `net` today; a resource on `read` / `write` / `env` / any other capability whose scoped deny is not yet matched narrows to the WHOLE capability rather than being ignored. That is fail-closed by construction — a deny that denies more than asked cannot widen authority — and it is the deliberate opposite of the grant surface's rule, where a scope the engine cannot ENFORCE is REFUSED at startup because ignoring it would silently GRANT blanket authority (§3, #1059). The two surfaces therefore differ for `read` / `write`: a GRANT scope narrows to a path root (§2), while a scoped deny on them still drops the whole capability until deny-side path matching is ruled. The XAP host's per-feature network narrowing (distribution spec §6.3, RULED: #728 CK-10) is the resource form's first consumer.

## §4 Enforcement
A capability-gated directive/builtin checks the active set at the effect point;
denial raises `E_CAP_DENIED` carrying the missing capability + the requested
resource (e.g. `[err code=… capability=net resource='api.example.com:443']`).
Denial is **not** catchable into success by the offending op (it is a normal
err value; `[?match]` / `[?else]` / `[?fallback]` may recover it). Grants, denials
and narrowings are **audit records on §2's audit channel** — `module=cx`,
`action=` `:grant` / `:deny` / `:narrow`, the missing capability and the
requested resource in a `[cap-grant]` / `[cap-denied]` / `[cap-narrowed]`
detail (`platform/audit.md` §11). A denial is a record AND a returned `[err]`;
recording it never suppresses it, and an audit sink that is unbound or faulted
never turns a denial into a success (`platform/audit.md` §6.5).

**Default-deny is normative everywhere (CLI + embedding).** `cx FILE` with
no grant runs pure-only. To keep deny-by-default *ergonomic* (declare-once, not
flag-every-run), three things are **required**:
1. **Actionable errors** — `E_CAP_DENIED` MUST name the exact grant to add (`program-caps-006`) (the
   `--allow-…=resource` flag or the `cx.pkg` capability line), not just "denied".
2. **Manifest grant (the ergonomics linchpin)** — a project's `cx.pkg`
   capability declaration (§3) is reviewed/granted once; trusted projects then
   run with **no per-invocation flags**. The manifest is also the supply-chain
   review surface (you see what a dependency requests).
3. **`--allow-all`** — an explicit, visible opt-out for fully-trusted local use.

## §5 Integration
- **`cx:eval` (M1–M5):** a fragment runs under a **subset** of the caller's set
  (M3 generalized to all capabilities — narrow-only). Adversary-controlled
  `source` with an empty set is pure-only.
- **`cx:eval-tree` / `[?eval]` (tree-eval, `code.md` §6.4.4):** reuses the
  `cx:eval` sandbox wholesale — same `eval` capability gate (denial at an inner
  effect point → `CXER0271`), same context-isolation, same module non-widening
  (`CXER4113`), and the **shared** recursion-depth counter (`CXER4114`).
  Tree-eval removes the *syntactic*-injection class (no parse step), but the
  *authority* of the evaluated tree is still bounded only by the capability set
  — wrap untrusted trees in `[?with-caps [deny …] …]`.
- **`[?cx include]`:** the existing include-root *is* the `read` scope; a program-time
  include (`cx:resolve-includes`) is also judged by the granted `read` roots, the refusal
  naming the grant to add (`cx-179`, `cx-180`, `cx-181`), while the CLI's `--include-root`
  pass reads on the caller's own authority.
- **`[?lib]` https:** module fetch needs `net`; offline/pinned resolution from
  `cx.lock` needs none.
- **Audit (`../stdlib/audit.md`):** the §2 audit channel. Every §4 grant,
  denial and narrowing is a record there; the module declares no capability of
  its own and its effects are the bound journal's backend's. A deployment whose
  specification requires audit binds a journal at start-up, and a required
  binding that is absent refuses at **boot** (`CXER6202`), never at the first
  event.
- **Debug (`../misc/debug.md`):** attaching a debugger and `eval`-in-frame are
  themselves capability/grant-gated; capability events appear in the audit
  channel above and in the effects trace.
- **Error pipeline (`code.md` §9.6):** a `report` sink that does network I/O
  (`[sink [http …]]`) needs `net`; a denied sink is a hook fault (out-of-band).
- **Secrets (`cxdm.md` §12):** `secret-reveal` is the capability that gates
  declassification.

## §6 Design decisions
- **(C1) Scoping granularity → coarse (v1):** host:port globs + path roots.
  The path-root half is specified in §2 above and ENFORCED for `read` and
  `write` (RULED: 1061-a): prefix semantics, the one canonical form with its
  case/Unicode limitation, the both-admitted symlink rule with its TOCTOU
  position, and the write asymmetry. Finer per-URL / per-file scoping, and a
  glob over paths, are the future extension.
- **(C2) Error code → `CXER0271`** (next free in the `CXER0270–0279`
  host-capability band, alongside the wasm wall-sleep code `CXER0270`).
  The GRANT surface is equally fail-closed (#713): an unknown capability
  name in a host grant spec/list — or the retired `cap:resource` scope
  spelling (`cap=resource` is THE scope spelling; `cap:` is the reserved
  capability-value address prefix, L114) — is the typed refusal
  `E_CAP_UNKNOWN` (`cx-err:CXER0274`) naming the bad token and the accepted
  set, and NO set is installed. The same code with the same posture covers
  an unknown capability name declared in a `[?def]`'s `[effects …]` clause
  (§2.1, `code.md` §12.2.7) — one refusal wherever a capability name is
  spelled. A typo'd grant must never become a silent
  no-grant: it flips denial fixtures false-green and makes the grant
  surface lie.
- **(C3) CLI default → default-deny** even for the CLI (least authority,
  Deno-proven), made ergonomic by the three §4 requirements (actionable errors +
  `cx.pkg` manifest grant + `--allow-all` opt-out). Embedding default is always
  deny.
- **(C4) Capability set as a CX value → yes (implemented, stream-5 L104):** the
  active set is exposed as an introspectable CX value via the zero-arg builtin
  **`[$caps]`** (classified `impure` in `code.md` §6.5.x — a `pure` body reading
  the grant set would break the §6.5.1 cap-set-invariance; capability-FREE by
  the §3 narrow-only invariant: a program can only observe its own authority,
  never exceed it). **Canonical form** — a map over the closed §2 eleven-name
  list, self-canonicalizing by key sort: granted-unscoped capability → `true`;
  granted-scoped capability → a sorted sequence of canonicalized scope strings
  (host globs lower-cased; path roots trailing-slash-normalized); ungranted
  capability → **absent**. **The `--allow-all` opt-out NORMALIZES to the
  explicit full grant set plus one policy field** (`private-range-allowed:
  true` — the §4.5 private-range-deny bypass, the single behavior the opt-out
  adds): one canonical form, not two (#713 item 3). A `[?with-caps]`-narrowed
  set is visible to `[$caps]` (the ACTIVE view) and never carries the policy
  field. This value is the `caps` component of the stream-5 `[computation]`
  record (`computation_identity.md` — where the ENTRY set is the hash basis).
  Example: `{net: ('api.example.com:443'), read: true}`.

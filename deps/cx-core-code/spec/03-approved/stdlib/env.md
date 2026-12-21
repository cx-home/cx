# `cx-stdlib/env` — environment variables, args, process metadata

```cx
[module-meta name=env ring=1 tier=B status=current]
```

**Status:** Current

Normative reference for the `cx-stdlib/env` sub-package.

---

## §1. Scope

`cx-stdlib/env` exposes process-level metadata to CX code:

- Environment variables — read / list / typed-defaults.
- Command-line arguments — raw `argv` and parsed flags + positional (argparse-equivalent).
- Process metadata — PID, executable path, cwd, hostname, OS / arch.
- Standard streams — stdin / stdout / stderr handles (I/O lives in [`cx-stdlib/io`](io.md)).
- Process termination — `exit(code)`.

Tier B runtime surface — necessarily impure.

## §2. Conceptual model

The environment is **process-global and read-only from CX code**: there are no setters. Mutating global process env is deferred — `setenv(3)` is not thread-safe. Subprocess env overrides go through the `:env` map on [`cx-stdlib/process`](process.md)'s `[$process:run]` / `[$process:spawn]`.

Command-line arguments are parsed once at process start; subsequent calls return cached values. Parsed flags use a declarative shape:

```cx
[?const ARG_SPEC [argspec
  [flag name="verbose" short="v" type=bool]
  [flag name="limit"   short="n" type=int    default=100]
  [flag name="output"  short="o" type=string required=true]
  [positional name="input-file" type=string required=true]]]

[?let [= $args [$env:parse-args ARG_SPEC]]
  [$env:flag $args "verbose"]]
```

## §3. Public function surface

### §3.1. Environment variables

```
[?def var      scope=public impure [returns [or string [sequence string]]] ($name::string) ...]
[?def vars     scope=public impure [returns map]              () ...]
[?def has-var  scope=public impure [returns bool]             ($name::string) ...]
```

- `var(name)` — value of env var, or **absence** (the empty sequence `()`) if unset. A var set to `""` returns `""` (distinct from unset → absence). Per the value-channel model ([`code.md`](../core/code.md) §9.1.2), an unset optional read signals "nothing here" via the **absence channel**, **never** `null` (the §9.1.2.1 no-conflation guard); extract with `[?else]` (`getOrElse`) or use `var-required` for a fault on miss.
- `has-var(name)` — true iff the var is set (distinguishes "set to empty string" from "unset").

#### §3.1.1. Typed defaults

```
[?def var-or-default scope=public impure [returns string] ($name::string $default::string) ...]
[?def var-int        scope=public impure [returns int]    ($name::string $default::int) ...]
[?def var-float      scope=public impure [returns float]  ($name::string $default::float) ...]
[?def var-bool       scope=public impure [returns bool]   ($name::string $default::bool) ...]
[?def var-required   scope=public impure [returns string] ($name::string) ...]
```

- `var-int` / `var-float` / `var-bool` return `default` **only** when the var is unset. When the var is set but unparseable, raise `CXER2504 E_ENV_PARSE_FAILED` (a malformed config value is an error, not a silent fall-back).
- `var-bool` accepts exactly `true` / `false` / `1` / `0` / `yes` / `no` / `on` / `off` (case-insensitive); the accepted set is pinned. Any other set value raises `CXER2504`.
- `var-required` raises `CXER2500 E_ENV_REQUIRED_MISSING` if unset.

### §3.2. Command-line arguments

```
[?def argv        scope=public impure [returns [sequence string]] () ...]
[?def parse-args  scope=public impure [returns element]           ($spec::element) ...]
[?def flag        scope=public pure   [returns any]               ($args::element $name::string) ...]
[?def positional  scope=public pure   [returns string]            ($args::element $name::string) ...]
[?def remaining   scope=public pure   [returns [sequence string]] ($args::element) ...]
[?def usage       scope=public pure   [returns string]            ($spec::element) ...]
```

- `argv()` is the **program's** argument vector, in the `sys.argv`
  shape `[resource, ...program-args]` (RULED: PYE-2, #926): `argv()[0]`
  names the **resource being run** — the program file path (shebang
  included), or the conventional placeholder `-e` (inline program) /
  `stdin` (stdin-fed program) — and `argv()[1..]` are exactly the
  arguments given after the resource at the invocation site
  ([`misc/cli.md`](../misc/cli.md) §3.7, the positional rule). cx's own
  flags are never visible here. A program's view of its arguments is
  **independent of how it was launched**.
- `parse-args(spec)` parses `argv()` and returns `[args [flags ...] [positional [sequence ...]] [unparsed [sequence ...]]]`.
- `usage(spec)` returns a human-readable usage string. Programs typically call this on `--help` or parse failure.

#### §3.2.1. Argument text → a typed value

`argv()` hands the program **strings**. There is no `[$parse]` verb and there
will not be one; three routes take the text to a value, and they differ by what
a bad input does. Pick by which answer the caller needs:

| Route | Where it lives | Bad input |
|---|---|---|
| `type=` on an `[argspec]` `[flag]` / `[positional]` | this module (§2, §3.2) — coercion at parse time, so a `type=int` flag reaches the program **as an int** | refuses: `CXER2502 E_ENV_FLAG_TYPE_MISMATCH` (§5), naming the flag |
| `[cast $v :int]` | the core language's single coercion path ([`spec/03-approved/core/code.md`](../core/code.md), `cast`) — the locked entry, per the codec contract's one-conversion-entry rule | refuses: `cx-err:CXER0290` |
| `[$strings:to-number $v]` (and `to-int` / `to-float`) | [`cx-stdlib/strings`](strings.md) — locale-free numeric parsing | the **absence channel** `()`, so `[?else [$strings:to-number $v] 0]` supplies a default |

Prefer `type=` when the value came from a declared flag — the refusal then
names the flag the user typed, which no later `cast` can do. Reach for
`to-number` when a non-numeric input is an ordinary case with a default, and
`cast` everywhere else. For grouping separators or non-ASCII digits use
[`cx-stdlib/locale`](locale.md) `parse-number-locale`.

### §3.3. Process metadata

```
[?def pid             scope=public impure [returns int]    () ...]
[?def ppid            scope=public impure [returns int]    () ...]
[?def executable-path scope=public impure [returns string] () ...]
[?def cwd             scope=public impure [returns string] () ...]
[?def hostname        scope=public impure [returns string] () ...]
[?def username        scope=public impure [returns string] () ...]
[?def os-name         scope=public pure   [returns string] () ...]
[?def os-arch         scope=public pure   [returns string] () ...]
[?def cpu-count       scope=public impure [returns int]    () ...]
```

`username` names the user the process runs as: the effective uid's entry in the user database (`id -un`), never the login name of the session's controlling terminal (getlogin), which a launchd- or daemon-started session hands to whoever owns the session; the uid as text when the database has no entry. `os-name` / `os-arch` are pure (constant for the process lifetime). `os-name` ∈ `{"linux","darwin","windows","freebsd",…}`; `os-arch` ∈ `{"amd64","arm64","x86",…}`. `cpu-count` is the logical CPU count (includes hyperthreads).

### §3.4. Standard streams

```
[?def stdin      scope=public impure [returns element] () ...]
[?def stdout     scope=public impure [returns element] () ...]
[?def stderr     scope=public impure [returns element] () ...]
[?def write-line scope=public impure [returns null] ($text::string) ...]
[?def write-error-line scope=public impure [returns null] ($text::string) ...]
[?def stack            scope=public impure [returns any]  () ...]
```

`stdin` / `stdout` / `stderr` return handle elements; pass them to
[`cx-stdlib/io`](io.md) for actual I/O.

`write-line(text)` writes `text` followed by one `\n` to **this invocation's
own standard output (fd 1)** and flushes, so the line is visible as it happens
rather than at exit. It is the narrowest possible form of that: one string, no
handle argument, fd 1 and nothing else, and so it **requires no capability**
(RULED: 1316-c2 — [`spec/03-approved/core/security.md`](../core/security.md) §2: stdout is
the invocation's answer channel, not the filesystem). It is the fd-1 counterpart
of [`cx-stdlib/log`](log.md), which writes fd 2 ungated for the same reason.
`write-error-line(text)` is its fd-2 twin: one line to **this invocation's own
standard error**, flushed, under no grant, for a program's own diagnostics
where `log`'s structured record is not wanted — `[$io:write-line [$env:stderr] …]`
charges `write` for the reason below (cx-core-code#201;
env-core201-write-error-line-ungated).

`stack()` answers the calls now running on this thread, innermost first, as
`[frame fn=NAME pos='LINE:COL']` values — debug.md §3's frame, without a
debugger: each walked call of a `[?def]` or function value by name, at its
call's position; the empty sequence at top level. A compiled or native run's
own calls do not appear (they keep no frames). It is impure — it observes the
calling context — and takes no capability: a program's own call stack is not
ambient authority (cx-core-code#186, RULED: IDIOM-1;
env-core186-stack-names-the-running-calls).

It exists so a long-running program can be LIVE without demanding a
whole-filesystem grant: `[$io:write-line [$env:stdout] …]` charges `write`
(`io.md` §7) because an `io` handle may name a file, and `--allow-write` does
not narrow to a resource (#1059). Reach for `write-line` for a program's own
progress and results; reach for `io` when the destination is a file, and for
`log` when the text is a diagnostic. Bytes, no-newline writes and any other
stream still go through `io` with the handles above — this is one line to one
stream, not a second I/O surface.

### §3.5. Process termination

```
[?def exit   scope=public impure [returns null] ($code::int) ...]
[?def abort  scope=public impure [returns null] () ...]
```

- `exit(code)` — flush pending I/O, run finalizers, terminate with `code`. If `[?async]` workers are active, waits up to a short grace period (default 5 s; configurable via `[?async shutdown-grace-ms=N]`).
- `abort()` — immediate termination without flushing. Use only for unrecoverable corruption.

#### §3.5.1. Running code when this program is signalled

```
[?def on-signal scope=public impure [returns null] ($signals $fn) ...]
```

`on-signal` registers FN for each of SIGNALS — one atom or a sequence of `:term`, `:hup`, `:int` — so a program that is stopped (a `kill`, a service manager's unload, a lost terminal) still writes its verdict (cx-private#1705, RULED: STREAM-1). When one of them arrives the runtime records it, and at its next **safe point** calls FN with the signal's atom, then exits with status **128 + the signal number** (`143` for `:term`), as a shell reports a killed command. The handler runs once; a second signal during it is ignored. A later registration for the same signal replaces the earlier. Signals not named keep their default disposition.

The safe points are every evaluation step and the wait loop of a blocking `process:run`: a run in flight stops waiting, takes its child down with process.md §4.5's escalation, and returns, so the handler is not held up by the child. A handler that never returns is ended by `SIGKILL`, which no program can trap.

Any other atom (`:kill` and `:stop` cannot be trapped by any process), an empty SIGNALS, or a FN that is not a function raises `CXER0100`; POSIX only (Windows raises `CXER0100`). Ungated, like `exit` (§7). (`env-067` … `env-070`)

### §3.6. The OS keychain

```
[?def keychain-read scope=public impure [returns [or string [sequence string]]] ($service::string $account::string) ...]
```

`keychain-read` reads **one generic-password item** of the operating system's keychain — the item whose service is SERVICE and whose account is ACCOUNT — and answers its value as a string (cx-platform-secrets#2: the custody ladder's keychain rung, `secrets.md` §7, reads through this one verb).

- **macOS** reads the user's keychain search list through `/usr/bin/security find-generic-password -s SERVICE -a ACCOUNT -w`; **Linux** reads the Secret Service through libsecret's `secret-tool lookup service SERVICE account ACCOUNT`. The reader is found by absolute path only (`/usr/bin`, `/usr/local/bin`, `/bin`), never through `PATH`, and it is an implementation detail of the effect point: the read charges `keychain`, never `subprocess` (§7).
- **Absence** is the empty sequence `()`, as `var` signals it: no item with that service and account.
- **The keychain cannot be asked** — no reader on this platform, a locked keychain, no Secret Service session, a refused access prompt, or any other failure of the reader — raises `CXER2505 E_ENV_KEYCHAIN_UNAVAILABLE`, naming the reader, its exit status and the item's service and account; it never carries the value or the reader's output.
- An empty SERVICE or ACCOUNT raises `CXER0100`.
- `keychain-read` never writes: an item is put into the keychain with the operating system's own tool (Keychain Access or `security add-generic-password` on macOS, `secret-tool store` on Linux).

## §4. Edge cases

- **Encoding.** Env vars are bytes on Unix (CX assumes UTF-8; invalid sequences surface as escape-prefixed strings) and UTF-16 on Windows (transcoded to UTF-8).
- **Args parsing.** `--flag=value` and `--flag value` both supported. `-vn 10` clusters as `-v -n 10`. `--` terminates flag parsing. Unknown flags raise `CXER2501 E_ENV_UNKNOWN_FLAG` unless `[argspec allow-unknown=true]`.

## §5. Error codes

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER2500` | `E_ENV_REQUIRED_MISSING` | `var-required` on unset var |
| `CXER2501` | `E_ENV_UNKNOWN_FLAG` | `parse-args` on unrecognised flag (unless `allow-unknown`) |
| `CXER2502` | `E_ENV_FLAG_TYPE_MISMATCH` | `parse-args` on un-parseable typed flag value |
| `CXER2503` | `E_ENV_POSITIONAL_MISSING` | `parse-args` on missing required positional |
| `CXER2504` | `E_ENV_PARSE_FAILED` | `var-int` / `var-float` / `var-bool` when set-but-unparseable |
| `CXER2505` | `E_ENV_KEYCHAIN_UNAVAILABLE` | `keychain-read` when the keychain cannot be asked (§3.6) |

## §6. Conformance fixtures

Under `conformance/stdlib/env.cxd`:

- `var("HOME")` returns the env value; `var("NONEXISTENT")` returns **absence** (the empty sequence `()`); a var set to `""` returns `""`.
- `has-var` distinguishes unset from set-to-empty.
- `var-int("PORT", 8080)` returns 8080 when unset; with `PORT=abc` raises `CXER2504` (no fall-back).
- `var-bool` accepts all of `true/false/1/0/yes/no/on/off` (case-insensitive); `BOOL=maybe` raises `CXER2504`.
- `var-required` on missing var raises `CXER2500`.
- `argv()` is the launcher-installed `[resource, ...program-args]` vector (§3.2, RULED: PYE-2): `cx tool.cx a b`, `./tool.cx a b` (shebang), `cx -e 'P' a b`, and a stdin-fed program all present the same shape, with `argv()[0]` naming the resource (`tool.cx` / `-e` / `stdin`). `argv()[0]` never equals `executable-path` under the `cx` launcher — the pre-PYE-2 identity claim is retired. In an embedded host that installs no program argv, `argv()` falls back to the host process's raw args.
- `parse-args` handles `--verbose`, `-v`, `--limit=10`, `-n 10`, declared positionals, extras into `remaining`, post-`--` positionals, unknown-flag → `CXER2501` unless `allow-unknown=true`.
- `os-name` / `os-arch` return non-empty strings consistent with the build target.
- `write-line` writes the line to fd 1 **under no grant at all** and returns `null`; the same text through `[$io:write-line [$env:stdout] …]` under no grant raises `CXER0271` naming `write`. Two calls arrive in order, each terminated by one `\n`, ahead of the program's own answer.

## §7. Capabilities

Effectful functions in `cx-stdlib/env` run under deny-by-default capabilities ([`spec/03-approved/core/security.md`](../core/security.md) §2): the effect point checks the active set and raises `cx-err:CXER0271` (E_CAP_DENIED, naming the missing capability and resource) when the grant is absent. Pure functions (in-memory transforms, parsing, formatting) require no capability.

Environment-variable reads require `env`; `hostname` and `username` are host/identity disclosure in the same spirit and also require `env`. `cwd` and `executable-path` disclose filesystem layout and require `read`. `keychain-read` reads a credential out of the OS keychain and requires its own capability, `keychain`, which `--allow-common` does not carry. The ambient process basics (standard streams, the fd-1 line-out, process identity, argument vector, CPU count, and process exit) require no capability: they are intrinsic to the running process and are never gated.

**`write-line` is ungated because fd 1 is not the filesystem** (RULED: 1316-c2, [`spec/03-approved/core/security.md`](../core/security.md) §2). Writing a line to the invocation's own answer channel is the same effect as returning a value, which every program does ungated; the `write` capability gates named paths that other principals can reach and that outlive the process, and a standard stream is none of those. `write-line` takes no handle, so the stream it reaches is a property of the NAME and is statically readable — which is what keeps this out of §2.1's per-call-derived set.

**Program arguments are ungated by design** (RULED: PYE-3, #926):
`argv` and `parse-args` read the caller-supplied program argument
vector — the caller already exercised the authority by typing the
arguments at the invocation site, exactly as the program `FILE` path is
supplied without a grant. Deny-by-default gates **ambient** authority;
program args are not ambient. `var` and the other environment reads
stay behind `env` precisely because the environment *is* ambient
process state.

| Capability | Functions |
|---|---|
| `env` | `var`, `var-bool`, `var-float`, `var-int`, `var-or-default`, `var-required`, `vars`, `has-var`, `hostname`, `username` |
| `read` | `cwd`, `executable-path` |
| `keychain` | `keychain-read` |
| (none) | `stdin`, `stdout`, `stderr`, `write-line`, `write-error-line`, `stack`, `pid`, `ppid`, `argv`, `parse-args`, `cpu-count`, `exit`, `abort`, `on-signal` |

## §8. Cross-references

- [`spec/03-approved/stdlib/io.md`](io.md) — stdin/stdout/stderr handle consumers.
- [`spec/03-approved/stdlib/path.md`](path.md) — `executable-path` and `cwd` are filesystem paths.
- [`spec/03-approved/stdlib/process.md`](process.md) — subprocess environment via the `:env` map on `[$process:run]` / `[$process:spawn]`.
- [`spec/03-approved/stdlib/strings.md`](strings.md) — `to-number` / `to-int` / `to-float`, the absence-signalling route for argument text (§3.2.1).
- [`spec/03-approved/stdlib/locale.md`](locale.md) — `parse-number-locale`, for grouping separators and non-ASCII digits.
- [`spec/03-approved/core/code.md`](../core/code.md) — `cast`, the language's single coercion entry (§3.2.1).

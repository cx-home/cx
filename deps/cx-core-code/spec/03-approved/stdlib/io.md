# `cx-stdlib/io` — file and stream I/O

```cx
[module-meta name=io ring=1 tier=B status=current]
```

**Status:** Current

Normative reference for the `cx-stdlib/io` sub-package.

---

## §1. Scope

`cx-stdlib/io` provides file and stream I/O — reads, writes, line iteration, file system queries, directory operations, tempfile helpers. Bridges the streaming events API ([`spec/03-approved/core/streaming.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/streaming.md)) and integrates with `cx-stdlib/path` (path syntax) and `cx-stdlib/env` (std-stream handles).

Tier-B runtime — necessarily impure. All operations may raise OS-level errors (permission denied, no space, etc.) mapped to error codes.

## §2. Conceptual model

### §2.1. File handles

A file handle is an opaque element wrapping the OS-level file descriptor:

```cx
[file
  path="/var/log/app.log"
  mode="r"
  fd=5
  encoding="utf-8"]
```

Created by `open` / `open-with-opts`; consumed by stream operations; closed via `close` or auto-closed when the handle goes out of scope.

### §2.2. Open modes

| Mode | Read | Write | Truncate | Create | Append |
|---|---|---|---|---|---|
| `"r"` | ✓ | | | | |
| `"r+"` | ✓ | ✓ | | | |
| `"w"` | | ✓ | ✓ | ✓ | |
| `"w+"` | ✓ | ✓ | ✓ | ✓ | |
| `"a"` | | ✓ | | ✓ | ✓ |
| `"a+"` | ✓ | ✓ | | ✓ | ✓ |
| `"x"` | | ✓ | | (must not exist) | |

### §2.3. Whole-file vs streaming

Whole-file operations (`read-file`, `write-file`) materialize entire content in memory. Streaming operations (`open` + `read-bytes` + `read-line` + lazy iterators) handle arbitrary-size inputs with bounded memory.

## §3. Public function surface

### §3.1. Whole-file convenience

```
[?def read-file        scope=public impure [returns string]            ($path::string) ...]
[?def read-file-bytes  scope=public impure [returns bytes]             ($path::string) ...]
[?def read-file-lines  scope=public impure [returns [sequence string]] ($path::string) ...]
[?def write-file       scope=public impure [returns null]              ($path::string $content::string) ...]
[?def write-file-bytes scope=public impure [returns null]              ($path::string $content::bytes) ...]
[?def write-file-lines scope=public impure [returns null]              ($path::string $lines::[sequence string]) ...]
[?def append-file      scope=public impure [returns null]              ($path::string $content::string) ...]
[?def append-file-bytes scope=public impure [returns null]             ($path::string $content::bytes) ...]
[?def update-file      scope=public impure [returns null]              ($path::string $content::any $opts::map {}) ...]
[?def bind             scope=public impure [returns null]              ($prefix::string $rows::map) ...]
```

`read-file` assumes UTF-8 and raises `CXER3400 E_IO_ENCODING_INVALID` on invalid UTF-8 (use `read-file-bytes` for binary). `write-file` creates or truncates; atomic-via-tempfile-rename on POSIX, best-effort on Windows.

`update-file path content {if-version: v}` replaces a file that **exists** (absent: `CXER3401`); the whole new content is written under a temporary name beside it and renamed over it, so a reader never sees half of it. With `if-version` (the `version` attribute of `stat`) it replaces the file only while it is still at that version; otherwise it raises `CXER3417 E_IO_CHANGED` and writes nothing. `update-file path fn` reads the file, applies `fn` to its content (a string, or bytes when the content is not UTF-8), and writes `fn`'s answer under the version it read, reading again on `CHANGED` (at most 8 tries, then `CXER3417`). `update-file` charges `read` and `write` and judges its path under both root sets, as `edit-file` does. `bind` is §4.7's.

Every call of this section, and `stat`, `exists`, `is-file`, `is-directory`, `size`, `modified-time`, `remove`, `rename`, `list-dir` and `make-dir`, takes an **address** in place of a path (§4.7).

### §3.2. Streaming handles

```
[?def open           scope=public impure [returns element] ($path::string $mode::string) ...]
[?def open-with-opts scope=public impure [returns element] ($path::string $opts::map) ...]
[?def close          scope=public impure [returns null]    ($handle::element) ...]
```

Opts:

| Key | Default | Semantics |
|---|---|---|
| `mode` | `"r"` | Open mode (§2.2) |
| `encoding` | `"utf-8"` | For text-mode reads |
| `buffer-size` | `8192` | Read/write buffer bytes |
| `line-terminator` | `"auto"` | `"auto"` / `"lf"` / `"crlf"` |
| `atomic` | `false` | When `true`, raises `CXER3410 E_IO_ATOMIC_UNSUPPORTED` rather than performing a silent non-atomic overwrite on platforms / filesystems that cannot guarantee atomicity. Default `false` keeps the best-effort policy of §4.2. |

The options key set is closed: a key not in this table is refused by name with `cx-err:CXER0100`, before the capability gate (README §4.1; cx-private#1812, case `io-117`; RULED: GAPS-1).

### §3.3. Stream operations

```
[?def read-bytes     scope=public impure [returns bytes]  ($handle::element $n::int) ...]
[?def read-line      scope=public impure [returns string] ($handle::element) ...]
[?def read-all       scope=public impure [returns string] ($handle::element) ...]
[?def read-all-bytes scope=public impure [returns bytes]  ($handle::element) ...]
[?def write-bytes    scope=public impure [returns null]   ($handle::element $b::bytes) ...]
[?def write-string   scope=public impure [returns null]   ($handle::element $s::string) ...]
[?def write-line     scope=public impure [returns null]   ($handle::element $s::string) ...]
[?def flush          scope=public impure [returns null]   ($handle::element) ...]
[?def seek           scope=public impure [returns null]   ($handle::element $offset::int $whence::atom) ...]
[?def tell           scope=public impure [returns int]    ($handle::element) ...]
[?def truncate       scope=public impure [returns null]   ($handle::element) ...]
[?def is-eof         scope=public impure [returns bool]   ($handle::element) ...]
```

`read-line` reads until line terminator; returns empty string at EOF (use `is-eof` to distinguish). `read-bytes` answers at most `n` bytes, and the empty bytes once the handle is at its end (a file's end or a closed stream) — the end is a read of nothing, never an err. `seek`'s `whence` is `:start` / `:current` / `:end`. `truncate` cuts the handle's file at its current position — the bytes before `tell` stay, the rest is dropped, in place (POSIX `ftruncate`; Python's `f.truncate()`); the handle must be open for writing (a read-only handle or a standard stream refuses `CXER0100`), and it requires `write` (cx-core-code#188; case io-core188-truncate-at-position).

### §3.4. Lazy line iteration

```
[?def line-iter scope=public impure [returns [iterator string]] ($handle::element) ...]
```

Returns a lazy iterator over file lines, read from where the handle stands — one line per pull, so a line `read-line` already took is not read again. Memory-bounded regardless of file size: `[?for]`, `[?reduce]` and `[$count]` reading it in place hold the line in hand. Single-use stream (a second walk is `CXER0105`); closes its backing handle on exhaustion (walked to EOF). Does not close on early stop (short-circuiting `[where …]`, `[take …]` prefix, error before EOF) — wrap the handle in `[?with-open]` to guarantee close on every exit path.

```cx
[?with-open [$io:open "/var/log/app.log" "r"] $f
  [?for [in $line [$io:line-iter $f]]
    [where [$strings:contains $line "ERROR"]]
    [yield [$json:parse $line]]]]
```

`[?with-open]` ([`spec/03-approved/core/code.md`](../core/code.md) §8.10.7) binds an opened resource and guarantees `close` on scope exit — normal return and error-unwind, LIFO across multiple bindings. Because `close` is idempotent, the iterate-to-EOF case is well-defined; the early-exit / error cases are exactly what `[?with-open]` covers that exhaustion does not.

### §3.5. File system queries

```
[?def exists         scope=public impure [returns bool]     ($path::string) ...]
[?def is-file        scope=public impure [returns bool]     ($path::string) ...]
[?def is-directory   scope=public impure [returns bool]     ($path::string) ...]
[?def is-symlink     scope=public impure [returns bool]     ($path::string) ...]
[?def stat           scope=public impure [returns element]  ($path::string) ...]
[?def size           scope=public impure [returns int]      ($path::string) ...]
[?def modified-time  scope=public impure [returns datetime] ($path::string) ...]
[?def created-time   scope=public impure [returns datetime] ($path::string) ...]
```

`stat` returns the full structured element:

```cx
[stat
  path="/var/log/app.log"
  size=12345
  is-file=true
  is-directory=false
  is-symlink=false
  modified="2026-05-26T14:30:00Z"
  created="2026-05-20T08:00:00Z"
  permissions="rw-r--r--"
  owner="alice"
  group="users"
  version="1748269800000000000-12345"]
```

`version` is an opaque token: two equal tokens name the same content. Locally it is the modification time in nanoseconds and the size; on an address it is the carrier's (§4.7). `update-file`'s `if-version` takes it.

### §3.6. Directory operations

```
[?def list-dir    scope=public impure [returns [sequence string]] ($path::string) ...]
[?def make-dir    scope=public impure [returns null]   ($path::string) ...]
[?def make-dirs   scope=public impure [returns null]   ($path::string) ...]
[?def remove      scope=public impure [returns null]   ($path::string) ...]
[?def remove-dir  scope=public impure [returns null]   ($path::string) ...]
[?def remove-tree scope=public impure [returns null]   ($path::string) ...]
[?def rename      scope=public impure [returns null]   ($from::string $to::string) ...]
[?def copy        scope=public impure [returns null]   ($from::string $to::string) ...]
[?def copy-tree   scope=public impure [returns null]   ($from::string $to::string) ...]
[?def symlink     scope=public impure [returns null]   ($target::string $link::string) ...]
[?def readlink    scope=public impure [returns string] ($path::string) ...]
```

`make-dirs` creates intermediate directories. `remove-tree` is recursive and destructive: it does not follow symlinks (§4.3) and raises `CXER3411 E_IO_REFUSED_ROOT_DELETE` if the resolved path is a filesystem root (§4.6).

### §3.7. Globbing

```
[?def glob      scope=public impure [returns [sequence string]]  ($pattern::string) ...]
[?def glob-iter scope=public impure [returns [iterator string]]  ($pattern::string) ...]
[?def walk      scope=public impure [returns [iterator element]] ($root::string $follow-links=true) ...]
```

- `glob` — eager; returns a `[sequence string]` of matching paths.
- `glob-iter` — lazy; yields paths on demand. Single-use stream; closes its backing directory handle on exhaustion; wrap in `[?with-open]` for early-exit close.
- `walk` — lazy; yields one `[dir-entry path=... is-file=... is-directory=... depth=...]` element per filesystem entry in recursive traversal order. `[take …]` / short-circuit `[where …]` stops the walk early. To materialize eagerly, force with `[?to-sequence [$io:walk $root]]`. **Links and cycles** (cx-home/cx-core-code#146, RULED: STREAM-1): with `follow-links=true` (the default, §4.3) the walk descends into a symlinked directory; with `follow-links=false` it yields the link's entry and does not descend, as `find` does by default. In both modes every directory is entered at most once per walk: the walk keys every directory it has entered (the root counted) by (device, inode), so a link cycle yields the entry that closes it and stops there instead of repeating the tree to the path limit, and a tree reached through two links (or a link and its own path) is walked once, under whichever path the traversal reaches first; the entry of the other is yielded and not descended into. The work is bounded by the number of directories, also over a DAG of links.

### §3.8. Tempfile

```
[?def temp-file       scope=public impure [returns element] ($prefix::string $suffix::string) ...]
[?def temp-dir        scope=public impure [returns string]  ($prefix::string) ...]
[?def system-temp-dir scope=public impure [returns string]  () ...]
```

`temp-file` creates a fresh open temp file handle (auto-deleted on close: `$io:close` removes the file, on the write grant `temp-file` charged when it created it — the handle carries it; `io-118`, *RULED: STREAM-1; cx-core-code#48*). `temp-dir` creates a fresh empty temp directory (caller cleans up via `remove-tree`). `system-temp-dir` answers `TMPDIR` when it is set and non-empty, else the OS temp path, and `temp-file` / `temp-dir` make their names under that directory; `TMPDIR` is used as given — no symlink or relative-path resolution (RULED: TMPD-1; `io-112`, and `vcx/tests/stdlib_umbrella_test.v`'s `test_io_temp_honours_tmpdir_set`, `_unset_falls_back`, `_relative_as_given`). `temp-file` and `temp-dir` CREATE a path, so they charge the `write` grant and judge the exact path they create against the granted write roots: under `--allow-read` alone each is `CXER0271` naming the directory and `--allow-write`, and under `--allow-write=<root>` a temp directory outside `<root>` is `CXER0271` naming the path and the `--allow-write=` flag, nothing created; `system-temp-dir` creates nothing and stays a `read` — its answer is a path, not a secret (RULED: TMPW-1; `io-113`, `io-114`, `io-115`, and `vcx/tests/stdlib_umbrella_test.v`'s `test_io_temp_judged_against_the_write_roots`).

### §3.9. File locking

```
[?def lock   scope=public impure [returns element] ($handle::element $kind::atom) ...]
[?def unlock scope=public impure [returns null]    ($handle::element) ...]
```

`kind` is `:shared` (multiple readers) or `:exclusive` (one writer). Advisory on POSIX (`flock`); mandatory on Windows. Best-effort across NFS / FAT / etc.

### §3.10. Continuous filesystem watch

```
[?def watch       scope=public impure [returns element] ($path::string) ...]
[?def watch-next  scope=public impure [returns element] ($handle::element $timeout::int -1) ...]
[?def watch-close scope=public impure [returns null]    ($handle::element) ...]
```

`watch` begins a **recursive** filesystem watch over the directory `path` and returns an opaque watch handle (`[watch handle=N path=…]`). It is a real OS notification primitive — `inotify` on Linux, **FSEvents** on macOS — never a polling loop. `path` must be an existing directory (else `CXER3401` / `CXER3404`).

`watch-next` **blocks** until the next change under the tree and returns a change element:

```
[change path="/abs/path" op=created]      [change path="/abs/path" op=modified]
[change path="/abs/path" op=deleted]       [change op=overflow]
```

- `op` is one of `created`, `modified`, `deleted`, or `overflow`. Paths are absolute.
- The optional `timeout` (milliseconds) bounds the wait: on expiry `watch-next` returns the **absence channel** (the empty sequence — §9.1.2 of `code.md`, caught by `[?else]`), NOT a `null`. This lets a watcher poll an external shutdown flag between waits without busy-spinning. Omitted / negative `timeout` blocks indefinitely.
- **`[change op=overflow]`** is surfaced when the OS event queue overflows (`inotify` `IN_Q_OVERFLOW`) or coalesces under load (FSEvents `kFSEventStreamEventFlagMustScanSubDirs`). It carries no path; its contract is *"events were dropped — rescan the tree"*. A consumer that ignores overflow can silently drift out of sync, so it must respond with a full re-scan. This overflow-means-rescan contract is the `:coalesced-rescan` rung of the live-modes adapter guarantee ladder (live modes L134; the pack spec `live.md` §8) — `[$live:adapt-watch]` is the shipped consumer, declaring exactly this rung on its stream.
- A closed watch (see `watch-close`) makes a parked or subsequent `watch-next` return absence.

`watch-close` tears down the OS watch and **unblocks** any `watch-next` currently parked on the handle in another task (self-pipe on Linux; run-loop stop on macOS). It is idempotent — closing an already-closed or unknown handle is a no-op and never raises `CXER3409`.

`op` classification is best-effort and existence-anchored: a path that no longer exists is reported `deleted`, a freshly-appearing path `created`, an in-place change `modified`. Exactly-once `op` precision is not guaranteed (an editor's save may surface as several events); the recipe pattern (`examples/cxstore/dir-sync/watch.cx`) is therefore **idempotent re-ingest per change** plus **full re-scan on overflow**, which is correct under any coalescing.

A watch handle is an adapter-class delivery source at rung `:coalesced-rescan`
([`delivery.md`](../core/delivery.md) §3; RULED: U1.8a — the rung
vocabulary is the live-modes adapter ladder). The handle satisfies the
delivery.md §4 subscription contract, so the general `[?receive]`/`[?select]`
(code.md §10.4) accept it — a watcher waits on the filesystem AND its control
channel in one `[?select]`; `watch-next` remains the module spelling of the
single-message wait, unchanged.

## §4. Edge cases and policy

### §4.1. Encoding

`read-file` raises on invalid UTF-8. For lossy decode or binary, use `read-file-bytes` and decode explicitly via `cx-stdlib/bytes`.

### §4.2. Atomic writes

Default `write-file` writes to a tempfile + atomic rename on POSIX; falls back to direct overwrite on Windows. With `atomic=true` (an `open-with-opts` opt, §3.2), the operation raises `CXER3410 E_IO_ATOMIC_UNSUPPORTED` if the platform / filesystem cannot guarantee atomicity, rather than silently performing a non-atomic overwrite. The default `atomic=false` never raises `CXER3410`.

### §4.3. Symlink semantics

By default, operations follow symlinks. `stat-no-follow`, `is-symlink`, `readlink` provide explicit non-following access. `remove-tree` does NOT follow symlinks.

### §4.4. Concurrent access

The module does not synchronize concurrent reads/writes to the same file. Use `lock` / `unlock` explicitly. Atomic single-write operations are safe under concurrent attempts; last writer wins.

### §4.5. Path resolution

All path args are resolved per `cx-stdlib/path/absolute` — relative paths resolve against the current working directory at call time.

### §4.6. Destructive-operation guards

`remove-tree` carries one unconditional footgun guard:

- **Root guard.** `remove-tree` resolves its path argument and raises `CXER3411 E_IO_REFUSED_ROOT_DELETE` before deleting anything if the resolved path is a filesystem root (`/` on POSIX; a drive / volume root such as `C:\` or a bare UNC share root on Windows). The same guard fires if the path resolves to the root ancestor of the current working directory's volume. The check is on the resolved path, so `remove-tree("/foo/..")` is caught.
- **Symlink no-follow** (§4.3) — symlinks planted inside the tree cannot redirect the recursive delete outside it.

These guards are not a security boundary; they prevent the single most common catastrophic mistake (an unintended `remove-tree("/")` from a mis-joined path).

### §4.7. Addresses

An argument that starts with one of the closed set `file://`, `http://`, `https://`, `ftp://`, `ftps://`, `sftp://`, `s3://` is an **address**; anything else is a local path exactly as before (`./http://x` is a local file with an odd name). The calls are the same calls on every address: a program that reads, writes or updates a local file reads, writes or updates a remote one by changing the string alone (cx-private#2125).

- **Where the code lives.** Core owns this contract, the codes of §5, the dispatcher (`vcx/code/io_addr.v` parses the address, picks the carrier registered for its scheme, maps the carrier's failure class to one code) and the local carrier (a plain path and `file:///…` — `file://localhost/…` too — run the same local code; `file://` with any other host raises `CXER3412`). `cx-platform-net` owns one carrier per remote protocol and registers it at start (`io_register_carrier`): `sftp`, `ftp` + `ftps`, `http` + `https`, `s3`. Nothing of it lives in the store. A build without a scheme's carrier raises `CXER3412` "this build carries no `<scheme>`".
- **The address.** `scheme://[user@]host[:port]/path` (s3: `s3://bucket/key`); the path is percent-decoded; a query or fragment is not part of it. A password inside an address is refused with `CXER6310` (connector.md's `E_CONNECTOR_CREDENTIAL_INLINE`): the address says *where*, never *with what*.
- **The binding.** `[$io:bind "sftp://drop.example.com/srv/in/" {user: "drop", auth: [?secret …], known-hosts: "drop.example.com 22 ssh-ed25519 SHA256:…"}]` says once, for an address prefix, how to reach it: `user`, `auth` (the credential), `known-hosts` (sftp's host-key rows — public data; sftp never trusts a host key on first use), `tls`, and for s3 `region` and `endpoint`. **A credential is a `[?secret]` value.** The keys `auth`, `password`, `passphrase` and `secret` take nothing else: a bare value under one of them is refused where it enters with `CXER6310`, the code a password inside an address answers. A bound credential is kept beside the binding and never in it; a carrier reads it at its effect point with the consuming read (`io_binding_value`), it is never handed back to a program, and no error message carries it. A carrier that needs a value the binding does not hold answers `CXER3418 E_IO_UNBOUND`. The longest bound prefix that the address starts with at a `/` boundary applies; the prefix is the bound root, and nothing under it resolves outside it (`file_surface.md` §2.1). http(s) and anonymous ftp need no binding; s3 with none falls back to the `AWS_*` environment chain.
- **What the calls mean, identically everywhere.** `read-file*`: the whole file, octets unchanged. `write-file*`: create or replace the whole file; a reader never sees half of it (local and sftp: temporary name + rename; ftp: `STOR` temporary + `RNFR`/`RNTO`; s3 and http(s): one `PUT`). `update-file`: replace a file that exists, optionally only while unchanged since a version (local: mtime-ns + size, the replace under an advisory lock; sftp: mtime + size; ftp: `MDTM` + `SIZE`; s3: `ETag`, enforced by the peer with `If-Match`; http(s): `ETag`, checked by the client with a `HEAD` just before the `PUT` and sent as `If-Match` too; on ftp and sftp the client checks the version just before the rename). `append-file*`: add octets at the end (s3 and http(s): read + conditional `PUT`). `stat` / `exists` / `size` / `modified-time`: one `[stat]` element with `version`. `remove`: one file. `rename` stays on one carrier and host. `list-dir`, `rename` and `make-dir` are not carried on http(s), nor `make-dir` on s3: they raise `CXER3412`.
- **Write and update on plain http(s).** `write-file` is a `PUT` of the whole body; every conditional `PUT` is checked by the client with a `HEAD` just before it, and its header is still sent: `update-file` is a `HEAD` (404 or 410 is `CXER3401`, and nothing is sent) and then a `PUT` with `If-Match: *`; `update-file` with a version is a `HEAD` (a current `ETag` other than the version is `CXER3417`) and then a `PUT` with `If-Match: <ETag>`; an exclusive write is a `HEAD` (a file there is `CXER3403`) and then a `PUT` with `If-None-Match: *`; A peer answering 412 is `CXER3417` (`CXER3401` after `If-Match: *`, `CXER3403` after `If-None-Match: *`). A peer that honours `If-Match` and `If-None-Match` closes the window between the `HEAD` and the `PUT`; a peer that ignores them (stock nginx's dav module) leaves that window open, and a write landing inside it is replaced. `append-file` needs a peer that applies `If-Match` to a `PUT`: before the first append to a peer (scheme, host and port; once a run) the client sends one empty `PUT` with `If-Match: "cx-probe"` to a scratch name beside the file (`.cx-probe-<16 hex>`). A 412 proves the peer, and the append is a `GET`, the same `HEAD` on the version it read (another version reads again, three times, then `CXER3417`) and a `PUT` with `If-Match` (`If-None-Match: *` for a new file) — a compare-and-write by the peer, so no octets are lost; any other answer refuses the append with `CXER3412` and nothing is read or written (a peer that created the scratch file has it removed; unreachable, permission and read-only answers raise their own codes). `remove` is a `DELETE`. A server that answers 405 or 501 to a `PUT` or `DELETE` is a **read-only source**: `CXER3415`, the code a read-only local mount or a read-only ftp account raises.
- **Not carried on an address.** `open` and the handle calls, `watch`, `lock`, `symlink`, `readlink`, `copy`, `copy-tree`, `glob`, `walk`, `temp-file`, `remove-dir`, `remove-tree`, `make-dirs`, `is-symlink`, `created-time` raise `CXER3412` on a remote address.
- **One code per situation.** The carrier's class picks the code of §5; the carrier's own code (an errno, its module's `CXER`, an HTTP status) rides along as the error's `cause=` attribute: missing file `CXER3401`; no permission (401/403, `EACCES`) `CXER3402`; exists and not replaced `CXER3403`; not carried `CXER3412`; read-only source `CXER3415`; refused / unreachable (connection refused, DNS, timeout, session lost) `CXER3416`; changed since the version `CXER3417`; no binding / host key not bound `CXER3418`; login failed `CXER3419`; busy `CXER3420`; a bound reached `CXER3421`; a path leaving the bound root `CXER3422`; directory not empty `CXER3423`. A module called directly (`[$sftp:get …]`) keeps its own codes.
- **Capabilities.** A remote address charges `net` for its host (and the carrier's client runs the scoped grant and the SSRF guard at its dial) — never `read` or `write`, so `--allow-read` alone never opens a network door. The grant is judged before the carrier is looked up: without `net` a remote address raises `CXER0271` in every build, and `CXER3412` ("this build carries no `<scheme>`") is told only to a program that holds `net`. A `file://` address charges exactly what its path charges.
- **cx data files** read through this same resolver: every entry point that reads a data document from a path takes an address too — the CLI's `--data=ADDR`, `cx eval --data=ADDR`, the convert surface's input (`cx ADDR --from=FMT`), `cx table`, `cx select`, `cx canonical`, `cx hash`, `cx eq`, `cx diff`, `cx validate`'s document and `cx schema infer`'s samples, and the builtins `test:fixture-load`, `i18n:load-catalog` and `mime:load-mime-types`. A builtin reads through `read-file`'s own dispatcher, so it charges what `read-file` charges on that address. A CLI entry holds the caller's authority, as its local read always has: `net` for exactly the typed host, for that one read, with the client's SSRF guard still in force. A failure keeps the entry's own exit status or error code, with the io code of §5 in its message. A build without io's carriers (the data-profile `cx`) answers `CXER3412` for an address. Loading *code* from an address is out of scope: the program file, `[?lib]`, imports, and schemas (`schema.md` §13).

## §5. Error codes

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER3400` | `E_IO_ENCODING_INVALID` | `read-file` on invalid UTF-8 |
| `CXER3401` | `E_IO_NOT_FOUND` | Operation on non-existent path |
| `CXER3402` | `E_IO_PERMISSION_DENIED` | OS permission denial |
| `CXER3403` | `E_IO_ALREADY_EXISTS` | `open "x"` mode when file exists |
| `CXER3404` | `E_IO_NOT_A_DIRECTORY` | Directory operation on file |
| `CXER3405` | `E_IO_IS_A_DIRECTORY` | File operation on directory |
| `CXER3406` | `E_IO_BROKEN_PIPE` | Write to closed pipe |
| `CXER3407` | `E_IO_DISK_FULL` | OS reports out-of-space |
| `CXER3408` | `E_IO_NAME_TOO_LONG` | Path exceeds OS max |
| `CXER3409` | `E_IO_HANDLE_CLOSED` | Operation on already-closed handle (NOT raised by idempotent `close` of an already-closed handle) |
| `CXER3410` | `E_IO_ATOMIC_UNSUPPORTED` | `atomic=true` requested but the platform / filesystem cannot guarantee an atomic whole-file replace (§4.2) |
| `CXER3411` | `E_IO_REFUSED_ROOT_DELETE` | `remove-tree` resolved to a filesystem / drive root or the running volume's root ancestor (§4.6) |
| `CXER3412` | `E_IO_UNSUPPORTED` | `watch` on a platform with no filesystem-notification facility (§3.10) |
| `CXER3413` | `E_IO_TOO_MANY_OPEN` | The process or the system is out of file descriptors (EMFILE / ENFILE): an `open`, a whole-file read or write, a directory read at the open-file limit. A program can act on it — close handles, or raise the limit with `[$process:set-limit :nofile …]`. The message carries the errno |
| `CXER3415` | `E_IO_READ_ONLY` | A write to a read-only source: `EROFS`, an http(s) peer answering 405 / 501, a read-only account (§4.7) |
| `CXER3416` | `E_IO_UNREACHABLE` | An address's peer is refused or unreachable: connection refused, DNS, timeout, session lost (retryable; §4.7) |
| `CXER3417` | `E_IO_CHANGED` | `update-file` with a version the file is no longer at (§3.1, §4.7) |
| `CXER3418` | `E_IO_UNBOUND` | An address that needs a binding has none, or sftp's host key is not bound (§4.7) |
| `CXER3419` | `E_IO_AUTH` | An address's peer refused the login (§4.7) |
| `CXER3420` | `E_IO_BUSY` | An address's peer is busy; a retry can succeed (§4.7) |
| `CXER3421` | `E_IO_BOUND` | A listing or transfer bound of the binding is reached (§4.7) |
| `CXER3422` | `E_IO_ESCAPE` | A path leaves its binding's bound root (§4.7) |
| `CXER3423` | `E_IO_NOT_EMPTY` | A directory to remove or replace is not empty (§4.7) |
| `CXER3414` | `E_IO_OS` | Any other OS failure no code above names (EIO, ELOOP, …). The message carries the errno. An io failure is classified by its errno, then its text; it is never answered as `CXER3401` by default (cx-core-code#302) |

## §6. Conformance fixtures

Under `conformance/stdlib/io.cxd`:

- Whole-file round-trip: `write-file` then `read-file` returns identical content.
- Atomic write: crash mid-write does not leave partial file on POSIX.
- Atomic opt-in: `atomic=true` succeeds on POSIX; raises `CXER3410` on a platform that cannot guarantee atomicity; `atomic=false` never raises `CXER3410`.
- `read-line` reads lines correctly; distinguishes EOF from empty line.
- `line-iter` laziness: does not read all into memory; closes handle on exhaustion; `[?with-open]` closes on early exit / error (idempotent — no `CXER3409` on double close).
- Glob: patterns match expected file sets.
- Walk: lazy recursive walk visits all entries with correct `depth`; `[take …]` / short-circuit `[where …]` stops early; `[?to-sequence]` materializes eagerly.
- `stat` fields populated.
- `make-dirs("/tmp/a/b/c")` creates all intermediates.
- `remove-tree` recursive delete does not follow symlinks.
- `remove-tree` root guard: `remove-tree("/")`, `remove-tree(C:\)`, and a path resolving to a root (e.g. `"/foo/.."`) raise `CXER3411` before deleting anything.
- `temp-file` returns open handle; auto-deletes on close.
- Read-protected file raises `CXER3402` on open.
- An `open` of an existing file under a lowered soft `:nofile` limit, once the limit is reached, raises `CXER3413`, not `CXER3401`; a symlink loop raises `CXER3414` with its errno (`vcx/code/io_os_err_code_test.v`).
- Binary file via `read-file` raises `CXER3400`.
- Addresses (§4.7): `file:///…` round-trips as its path does; `read-file "sftp://h/x"` without the `net` grant raises `CXER0271` in every build, and under it with no carrier `CXER3412` — never `CXER3401`; a password in an address raises `CXER6310`; `update-file` with a stale version raises `CXER3417` and writes nothing; `update-file` of a missing file raises `CXER3401`; a write into a read-only mount raises `CXER3415`.
- `watch` / `watch-next` raise `cx-err:CXER0271` under the no-capability runner (`watch-close` propagates the nested `watch`'s denial). The granted, effectful behavior — a real change is reported by `watch-next`; a timeout returns absence; `watch-close` unblocks a parked `watch-next` — is proven behaviorally in `vcx/code/io_watch_test.v` (white-box, gated by `make test-vcx-code`) since it requires live filesystem effects and threads.

## §7. Capabilities

Effectful functions in `cx-stdlib/io` run under deny-by-default capabilities ([`spec/03-approved/core/security.md`](../core/security.md) §2): the effect point checks the active set and raises `cx-err:CXER0271` (E_CAP_DENIED, naming the missing capability and resource) when the grant is absent. Pure functions (in-memory transforms, parsing, formatting) require no capability.

`open` and `open-with-opts` require the capability matching the requested access: read mode (`"r"`) needs `read`; write or append mode (`"w"`, `"a"`) needs `write`. `close` requires no capability — it only releases an already-granted handle. `watch` and `watch-next` are read-path observers and require `read`; `watch-close` — like `close` — requires no capability.

| Capability | Functions |
|---|---|
| `read` | `open` (read mode), `read-all`, `read-all-bytes`, `read-bytes`, `read-file`, `read-file-bytes`, `read-file-lines`, `read-line`, `line-iter`, `stat`, `exists`, `is-directory`, `is-file`, `is-symlink`, `is-eof`, `list-dir`, `glob`, `glob-iter`, `walk`, `readlink`, `size`, `created-time`, `modified-time`, `tell`, `seek`, `system-temp-dir`, `watch`, `watch-next` |
| `write` | `open` (write/append mode), `open-with-opts`, `write-bytes`, `write-file`, `write-file-bytes`, `write-file-lines`, `write-line`, `write-string`, `append-file`, `append-file-bytes`, `make-dir`, `make-dirs`, `remove`, `remove-dir`, `remove-tree`, `rename`, `copy`, `copy-tree`, `symlink`, `lock`, `unlock`, `flush`, `truncate`, `temp-file`, `temp-dir` (each judged with the path it creates — §3.8, RULED: TMPW-1); `copy` and `copy-tree` also charge `read` for their source, judged under the read roots (security.md §2, cx-core-code#55, RULED: STREAM-1) |
| `read` + `write` | `edit-file`, `update-file` (one path, judged under both root sets) |
| `net` | every call on a remote address (§4.7), for the address's host |
| (none) | `close`, `watch-close`, `bind` |

## §8. Cross-references

- [`spec/03-approved/core/code.md`](../core/code.md) §8.10.7 — `[?with-open]` scoped-resource directive.
- [`spec/03-approved/core/streaming.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/streaming.md) — streaming events API this module bridges.
- [`spec/03-approved/stdlib/path.md`](path.md) — path syntax; all `path` args use that module's resolution.
- [`spec/03-approved/stdlib/env.md`](env.md) — stdin / stdout / stderr handles.
- [`spec/03-approved/stdlib/bytes.md`](bytes.md) — byte-level operations on file contents.

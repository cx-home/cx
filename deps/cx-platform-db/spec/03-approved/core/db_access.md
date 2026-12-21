# Database access — external engines (`$sql-*` / `$redis-*`)

**Status:** Current (owner G3 2026-07-11 — decision (a) adopt-shipped on #294)
**Tracks:** #294 (shipped surface had no owning spec); shipped via the
external-engines milestone, merged to `release/0.13.0`.

This spec is authored **from the shipped behavior** (issue #294): the
database-access surface went live on the `release/0.13.0` integration line without an
owning spec, which is drift by definition. Every normative statement below was
either **[verified]** by running programs against a live build (sqlite + redis
engines compiled in, plus the engine-less default build) or **[inferred]** from
the implementation source and marked as such. Any change *beyond* what is
written here goes spec-first. §11 records the conflict with the older
`modules/sqlite.md` design and the owner decision that resolved it.

Mental model (user-confirmed at design time): external databases are **not**
cxstore. They are separate surfaces exposing each engine's *own native power*
(SQL text, redis commands), not content-addressed document storage. Two
distinct flag families exist and must not be conflated: `-d cx_db_*` (this
spec — database access) vs `-d cxstore_*` (cxstore blob/columnar backends,
covered by the store spec and the cxstore working drafts).

---

## §1. Surface

### §1.1 SQL verbs (engine-neutral, compiled into every build)

The four SQL verbs are language builtins reached by bare head dispatch — no
`[?lib]` import, no module prefix:

```
[$sql-open  URL]                 -> [sql-db handle=N url='…']
[$sql-exec  HANDLE SQL PARAM*]   -> [result changes=N last-rowid=M]
[$sql-exec-many HANDLE SQL ROWS] -> [result changes=N last-rowid=M rows=K]   (§7.5; ROWS positional or named)
[$sql-exec-page HANDLE SQL ROWS] -> [result changes=N last-rowid=M rows=K]   (§7.6; one page in its own transaction; ROWS may be a page's act)
[$sql-page-rows ACT NEEDLES]     -> int   (§7.7; a page's row count, 0 when a needle is in its text)
[$sql-query HANDLE SQL PARAM*]   -> [rows [row [<col> 'val'] …] …]
[$sql-close HANDLE]              -> null
```

They are routed **unconditionally**: an engine-less build still resolves all
four names and answers with honest errors (§6). The engines behind them are
opt-in build gates (§2); the URL scheme at `sql-open` selects the engine.

`sql-exec` and `sql-query` run the *same* statement path and differ only in
result shaping: `sql-exec` returns the change summary, `sql-query` returns the
row set. A `SELECT` through `sql-exec` executes and returns a (meaningless)
change summary; an `INSERT` through `sql-query` **executes the insert** and
returns an empty `[rows]`. **[verified]** Callers choose the verb by the shape
they want, not by statement class.

### §1.2 Redis verbs (existence gated)

```
[$redis-open  URL]               -> [redis-db handle=N url='…']
[$redis-cmd   HANDLE WORD+]      -> RESP reply mapped to CX data (§8)
[$redis-close HANDLE]            -> null
```

Unlike the SQL verbs, the redis verbs **do not exist** on a build without
`-d cx_db_redis`: dispatch is compile-time gated, so `[$redis-open …]` on an
engine-free build fails name resolution —
`[err code=cx-err:CXER0136 message='E_NO_CALLABLE: no callable "redis-open"']`.
**[verified]**
This asymmetry (SQL verbs always resolve, redis verbs conditionally exist) is
shipped behavior, recorded here as-is. Since the **default build carries
`-d cx_db_redis`** (#520, §2), the redis verbs resolve on the shipped
artifact; the no-callable path applies to engine-free override builds
(`CX_ENGINES=''`) and wasm.

Redis is deliberately **one generic command verb**, not a fixed subset:
`[$redis-cmd HANDLE WORD+]` passes the words verbatim as a RESP command, so
the *entire* native redis command surface is reachable (`SET`, `GET`, `INCR`,
`RPUSH`, `HSET`, `SMEMBERS`, `SELECT`, pub/sub, server admin — anything the
connected server accepts). There is no command allowlist; authority is the
`net` capability at open (§5) plus whatever the server itself enforces.

### §1.3 What does not exist (shipped scope)

- No prepared-statement objects, no `prepare`/`bind`/`step`/`finalize` verbs.
- No transaction verbs — transactions are plain SQL statements (§9).
- No connection-pool surface; one open = one connection.
- No typed parameter binding and no typed result values (§7): everything
  crosses the boundary as text.
- No stdlib wrapper module: there is no `stdlib/db.cx`, no
  `[?lib 'cx-stdlib/db']`, no `[$db:…]` prefix form. The verbs are bare
  builtins only.

---

## §2. Build gates and engine matrix

Engines are compile-time build flags. Since #520 the **default build carries
sqlite + redis** (`vcx/Makefile` `CX_ENGINES ?= -d cx_db_sqlite
-d cx_db_redis` — threaded through the shipped `lib`/`cli` targets, the dev
targets, the `-prod` strictness checker, and every test-gate compile, so the
gate tests what the artifact ships): sqlite adds only binding code and
dynamic-links the **system** `libsqlite3` (macOS: SDK-provided; Linux:
`libsqlite3-dev` at build time), redis is a pure-V RESP client linking
nothing — measured cost **+155 KB (+2.1 %)** on the stripped CLI, verified
via `otool` (the only new load command is `/usr/lib/libsqlite3.dylib`).
postgres/mysql stay opt-in because they add runtime library dependencies
(`libpq` / `libmysqlclient`) the installer base can't assume. The **wasm**
build and any `CX_ENGINES=''` override build remain engine-free and link no
database client library (the historical default posture, still verifiable
via `otool`). Adding an engine never touches the neutral `sql.v` layer; each
engine is one gated file implementing the `SqlConn` trait
(`run(stmt, params) -> {cols, rows, changes, last_rowid}` + `shutdown`).

| Engine | Build gate | Default artifact | URL scheme(s) | Links | Capability at open | Status |
|---|---|---|---|---|---|---|
| sqlite | `-d cx_db_sqlite` | **yes** (#520) | `sqlite://` | system `libsqlite3` (dynamic) | `write` | **[verified]** live (this spec's evidence run) |
| postgres | `-d cx_db_pg` | no — opt-in | `postgres://`, `postgresql://` | `libpq` | `net` | **[verified]** live against a real server (`db-110-pg-open-exec-query-close`) |
| mysql | `-d cx_db_mysql` | no — opt-in | `mysql://` | `libmysqlclient` | `net` | **[verified]** live against a real server (`db-210-mysql-open-exec-query-close`) |
| redis | `-d cx_db_redis` | **yes** (#520) | `redis://` (`rediss://` accepted, see §4.4) | none (pure-V RESP client) | `net` | **[verified]** live (this spec's evidence run) |

Note the postgres gate is **`cx_db_pg`**, not `cx_db_postgres` (issue #294's
prose used the longer name; the flag in the build is `cx_db_pg`).

Opt-in engines build shipped-shape (#520 threaded `CX_DFLAGS` through the
production targets):

```
make -C vcx build CX_DFLAGS='-d cx_db_pg'          # + postgres (needs libpq)
make -C vcx build CX_DFLAGS='-d cx_db_pg -d cx_db_mysql'
```

Every binary reports its compiled-in engine set in `cx -v`
(`engines  sqlite redis`), probed from the same `$if` gates that select the
engine at `sql-open` — capability is discoverable without tripping
`CXER1100`.

Implementation anchors: `vcx/code/sql.v` (neutral layer),
`vcx/code/sql_sqlite_d_cx_db_sqlite.v`, `vcx/code/sql_pg_d_cx_db_pg.v`,
`vcx/code/sql_mysql_d_cx_db_mysql.v`, `vcx/code/redis_d_cx_db_redis.v`.

Verb availability per build (the **default build** is the sqlite + redis
column pair; "engine-free" = `CX_ENGINES=''` override or wasm):

| Verb | Engine-free build | Any `-d cx_db_{sqlite,pg,mysql}` build | `-d cx_db_redis` build |
|---|---|---|---|
| `sql-open` | resolves; `CXER1100` no-engine error | resolves; opens matching scheme | resolves; `CXER1100` unless a SQL gate is also present |
| `sql-exec` / `sql-query` / `sql-close` | resolve; behave per §3/§6 | same | same |
| `redis-open` / `redis-cmd` / `redis-close` | **do not resolve** (`no callable`) | do not resolve | resolve |

### §2.1 The backend registry — an open row set (RULED: 1455-a)

The backends are an **open** registry of rows, one per backend, and a row is
what a backend declares: its status, its URL scheme and build gate, its
placeholder dialect (§7.1), the keyset idiom a walk over it uses, the
isolation levels it honors, the attribute its state code rides on (§6.1) and
its catalog read. A module above this one reads a backend through its row —
the connector kit's `kind=db` adapter reads the dialect, the levels, the state
code and the catalog (`platform/connector.md` §3.8) — so a backend is added as
a row plus its one gated engine file (the `SqlConn` trait above), and nothing
in the neutral layer moves. The four backends this surface carries are the
first rows:

| Backend | Status | Scheme | Gate | Placeholders | Keyset walk | Isolation honored | State code | Catalog |
|---|---|---|---|---|---|---|---|---|
| sqlite | current | `sqlite://` | `-d cx_db_sqlite` (default) | `?`, `:name` numbered by first occurrence | `WHERE key > :after ORDER BY key LIMIT :size` | `serializable` only (§4.1) | `sqlite=` and its `sqlstate=` class | `sqlite_master` + `pragma_table_info` |
| postgres | current | `postgres://`, `postgresql://` | `-d cx_db_pg` | `$1 … $N` | the same | all four; `read-uncommitted` reads as `read-committed` | `sqlstate=` | `information_schema` |
| mysql | current | `mysql://` | `-d cx_db_mysql` | `?`, one per occurrence | the same | all four; InnoDB's default `repeatable-read` | `sqlstate=` | `information_schema` |
| redis | current | `redis://` | `-d cx_db_redis` (default) | none — words are the command (§8) | not declared: a key space has no keyset idiom this table names | `none` (§9) | `redis=` | none — a key space is not a schema |
| mssql | planned | — | — | — | — | — | — | — |
| oracle | planned | — | — | — | — | — | — | — |
| mongodb | planned | — | — | — | — | — | — | — |
| duckdb | planned | — | — | — | — | — | — | — |
| clickhouse | planned | — | — | — | — | — | — | — |
| snowflake | planned | — | — | — | — | — | — | — |
| bigquery | planned | — | — | — | — | — | — | — |

A `planned` row names a backend 1455-a lists as next and carries no engine
and no code — each is its own issue when it is scheduled, and its columns are
filled by that issue: `sql-open` refuses its scheme `CXER1100` as it refuses
any scheme it has no engine for (§6), and a `kind=db` gateway naming it
refuses `CXER6300` at validate, exactly as an unknown backend does, until its
row is `current` (`connector-361`). A `current` backend this binary was built
without refuses at the connector's `open`, naming the backend and its gate,
and is never skipped (`connector-359`); the walk itself is graded on every
`current` SQL backend over the same rows with the same stop reasons
(`connector-358` sqlite, `connector-370` postgres, `connector-380` mysql —
§12).

---

## §3. Connection lifecycle and handles

`sql-open` (and `redis-open`) register the live connection in a
**process-global registry** and return a plain CX element handle:

```
[sql-db  handle=0 url='sqlite://:memory:']
[redis-db handle=0 url='redis://127.0.0.1:6390']
```

- Handle ids are integers, monotonically increasing from `0` per process, per
  registry (SQL and redis registries are independent), never reused within a
  process. **[verified]**
- The handle is **plain data**, not an opaque reference: any element named
  `sql-db` carrying a numeric `handle=` attribute addresses registry slot N —
  the `url=` attribute is informational only. A forged/stale handle is not a
  capability violation; it simply misses the registry (§6, `CXER1120`).
  Possession of a live handle is the only post-open authority check (§5).
- `sql-close` shuts the connection down and frees the slot; closing an
  unknown/already-closed handle is **idempotent `null`**. **[verified]**
- Use after close = the slot is gone = `CXER1120 E_SQL: unknown sql handle N`.
  **[verified]**
- Nothing auto-closes: connections live until closed or process exit. An open
  transaction on an abandoned handle is neither committed nor rolled back by
  the layer (the engine's own disconnect semantics apply at process exit).
- The registry is process-wide; concurrent use of one handle from parallel
  evaluation is unspecified in its ORDER (matches the capability layer's
  documented single-threaded enforcement posture), and on sqlite it is sound:
  one statement at a time runs on a connection, so each statement — its binds,
  its steps, its rows — answers as it would alone, whichever `[par]` workers
  share the handle, and a statement that reaches a handle another worker closed
  is the use after close below (`CXER1120 E_SQL: unknown sql handle N`). The
  layer holds the connection's lock for the statement's whole run, so the
  engine's own per-call connection mutex is not used (the connection is opened
  `SQLITE_OPEN_NOMUTEX`; cx-platform-db#8). **[verified]** (`db-046`,
  cxdb_test.v `test_a_sqlite_handle_shared_by_threads_runs_one_statement_at_a_time`,
  `test_a_statement_after_another_threads_close_answers_unknown_handle`)

---

## §4. URL forms

`sql-open` splits the scheme at the first `://`; a URL without `://` has no
scheme and therefore no engine — `CXER1100` names the empty scheme.
**[verified]** (`sqlite:relative.db` → `no SQL engine for scheme ""`).

### §4.1 sqlite

`sqlite://<path>` — everything after `sqlite://` is the filesystem path,
relative or absolute; `:memory:` gives an in-memory database. The file is
created if absent (standard sqlite open semantics). **[verified]** An empty
path (`sqlite://`) is `CXER1101` malformed-URL. **[verified]**

### §4.2 postgres **[inferred]**

`postgres://…` or `postgresql://…`, passed **whole** to libpq's conninfo/URI
parser. Everything libpq accepts in URI form works (host, port, dbname, user,
password, options). Bare key=value conninfo strings do NOT work — scheme
dispatch requires the `postgres(ql)://` prefix, so a conninfo string never
reaches the engine.

### §4.3 mysql **[inferred]**

`mysql://[user[:password]@]host[:port]/dbname` — parsed by the layer itself.
Defaults: user `root`, empty password, host `127.0.0.1`, port `3306`, empty
dbname.

### §4.4 redis

`redis://[user:password@]host[:port][/db]` — parsed by the layer itself.
Defaults: host `127.0.0.1`, port `6379`. The userinfo's text after the last
`:` is the password (a lone `user@` token is treated as a password); the
username is otherwise ignored (redis AUTH with default user). A `/db` index
path segment is **ignored** — issue `[$redis-cmd $h 'SELECT' '2']` instead.
**[inferred]** from source except defaults, which the evidence run exercised.

**Caveat — `rediss://` is accepted but NOT TLS.** The parser strips a
`rediss://` prefix identically to `redis://` and dials plain TCP; no TLS is
negotiated. Shipped behavior, recorded honestly; treat `rediss://` as a trap
until a TLS client lands (candidate follow-up: reject it loudly instead).

---

## §5. Capability model

The **only** capability gate is at `open`, and it sits *behind* engine
selection:

| Point | Capability | Rationale |
|---|---|---|
| `sql-open` `sqlite://` | `write` | local file effect (sqlite creates/writes the db file) |
| `sql-open` `postgres://`/`postgresql://` | `net` | networked |
| `sql-open` `mysql://` | `net` | networked |
| `redis-open` | `net` | networked |
| `sql-exec` / `sql-query` / `sql-close` / `redis-cmd` / `redis-close` | none | possession of a live handle is the authority |

Deny-by-default per the security spec (`spec/core/security.md` model): with no
grant, a gated open raises
`CXER0271 E_CAP_DENIED: write capability required for sql open sqlite://…`
(**[verified]**, and the redis/net equivalent **[verified]**). Grants come
from the host (`--allow-write`, `--allow-net`, `--allow-all`, or the embedding
ABI's caps spec); `[?with-caps]` narrowing applies as everywhere else.

**Evaluation order at `sql-open`** (observable, so normative):

1. operand check — non-string URL → `CXER0100` (before anything else);
2. engine selection — scheme matched against *compiled-in* engines only;
   no match (unknown scheme, or engine not built) → `CXER1100`, **without**
   any capability check;
3. capability check for the matched engine → `CXER0271` on denial;
4. connect → `CXER1101` on failure.

Consequence: the same program + same (empty) grant answers `CXER1100` on an
engine-less build but `CXER0271` on a gated build — the error you get for
`sqlite://:memory:` reveals whether the engine is compiled in. Both paths
**[verified]**. `redis-open` checks `net` *before* parsing/dialing (its verbs
only exist on gated builds, so there is no no-engine path).

Note the open capabilities are the coarse v1 grants: `write` for sqlite is
not path-scoped, `net` for pg/mysql/redis is host-scopable exactly as the net
spec's host-scope grants define (`--allow-net` scoping applies to the dial).

---

## §6. Error model

All failures are **err values** (elements), not raised conditions: the program
continues, the CLI exits 0 with the err rendered. Codes reuse the store/effect
bands rather than claiming a new band:

| Code | Symbol | Fires when | Example message (verbatim from live runs) |
|---|---|---|---|
| `cx-err:CXER0108` | `E_ARG` | missing required operands — `sql-open`/`sql-close`/`redis-open`/`redis-cmd`/`redis-close` called with none, `sql-exec`/`sql-query` with fewer than two; checked before anything else | `E_ARG: sql-exec expects ($db, $sql, $params…)` |
| `cx-err:CXER0100` | `E_OPERAND_KIND` | `sql-open` URL not a string scalar; `sql-close` operand not a `[sql-db]` element; `redis-cmd`/`redis-close` operand not a `[redis-db]` element; `redis-cmd` with a handle but no command word | `E_OPERAND_KIND: sql-open expects a url string` |
| `cx-err:CXER0271` | `E_CAP_DENIED` | open without the required capability (gated builds) | `E_CAP_DENIED: write capability required for sql open sqlite://:memory:; none granted (grant via --allow-write)` |
| `cx-err:CXER1100` | `E_STORE_UNRESOLVED_BACKEND` | no compiled-in SQL engine matches the scheme | `E_STORE_UNRESOLVED_BACKEND: no SQL engine for scheme "sqlite" (rebuild with -d cx_db_sqlite / -d cx_db_pg / -d cx_db_mysql) in sqlite://:memory:` |
| `cx-err:CXER1101` | `E_STORE_BACKEND_UNREACHABLE` | connect/open failure (bad path, refused dial, malformed engine URL) | `E_STORE_BACKEND_UNREACHABLE: dial_tcp failed for address 127.0.0.1:6391 …` |
| `cx-err:CXER1120` | `E_SQL` / `E_REDIS` | everything at run time: unknown/stale handle, SQL syntax/constraint error (engine message passed through), redis error reply, bad operand shape at `sql-exec`/`sql-query`; when the failure is the backend's own, the element also carries the backend's state code as an attribute (§6.1) | `E_SQL: near "SELEKT": syntax error (1) (SELEKT 1)` / `E_REDIS: ERR unknown command 'NOSUCHCMD'` |

All rows **[verified]** live, the §6.1 attribute excepted — it is ruled here
and lands with the code that raises it. One sharp edge, shipped as-is and
recorded:

- **Operand-error asymmetry.** A non-handle first operand is `CXER0100` at
  `sql-close` but `CXER1120 E_SQL: expected a [sql-db] handle` at
  `sql-exec`/`sql-query` (the run path wraps its own operand validation into
  the E_SQL path). Same for a non-string SQL argument
  (`E_SQL: expected a SQL string`). **[verified]** Candidate tightening:
  uniform `CXER0100` for operand-kind everywhere; that change goes spec-first
  here before code moves.

History: the surface originally V-panicked on missing operands (`[$sql-open]`
took the process down — issue #305). The `CXER0108` arity guards above closed
that: all seven verbs answer the honest `E_ARG` err value, checked before the
operand-kind / engine / capability logic. **[verified]** on gated and
engine-less builds.

### §6.1. The backend's state code is an attribute, not prose

Every `CXER1120` the **backend** reported carries that backend's own state
code as a first-class attribute of the err element, written after `message=`:

| Backend | Attribute | Value |
|---|---|---|
| postgres | `sqlstate=` | the five-character SQLSTATE the engine reports |
| mysql | `sqlstate=` | the five-character SQLSTATE the engine reports |
| sqlite | `sqlite=` | the extended result code, decimal — equal to the primary result code where the failure has no extended one |
| sqlite | `sqlstate=` | the two-character SQLSTATE **class** that extended result code maps to, where the standard defines one for the failure, and absent where it does not |
| redis | `redis=` | the error reply's leading prefix word — `ERR`, `WRONGTYPE`, `NOAUTH`, `WRONGPASS`, … |

So the syntax error of the table above is answered as

```
[err code=cx-err:CXER1120 message='E_SQL: near "SELEKT": syntax error (1) (SELEKT 1)' sqlite=1 sqlstate=42]
```

Three rules hold the shape in place:

- **On every such failure.** The attribute is present whenever the backend
  answered — never omitted because a reader could find the code inside the
  message.
- **The message stays prose.** It keeps the engine's own words, unchanged.
  A reader classifying a database failure reads the attribute and never the
  message (`platform/connector.md` §3.8.3): a classifier reading a message
  string is a classifier a message change breaks.
- **No backend, no attribute.** A `CXER1120` this surface raises before the
  backend is reached — an unknown or stale handle, the operand-shape refusals
  of the asymmetry above — carries none, because there is no backend state to
  carry.

The sqlite class is not invented here: it is read from `platform/connector.md`
§3.8.3's classification table, which already names the sqlite symbol and the
postgres SQLSTATE of the same failure in one row.

(RULED: 1494-a.)

---

## §7. Parameter binding and result shapes

### §7.1 Parameters

Every argument after the SQL string is a bind parameter. Parameters are
**string or int scalars** (int: owner ruling 2026-10-30, cx-platform-db#8,
as the Python twin binds an int), and the boundary is **strict** (owner
ruling 2026-07-21, #524): any other scalar (float, bool), an element, or
absence in parameter position raises `cx-err:CXER0100` (`E_OPERAND_KIND`)
**naming the parameter** — `[$sql-query $db 'SELECT ? AS a' 7.5e0]` is a
CXER0100 telling you parameter 1 is not a string or int scalar; write `'7.5'` or convert
explicitly (`[$concat '' $v]`). The pre-ruling behavior (silent bind as
`''`) was a recorded silent-wrong-answer and is retired — same doctrine as
the type-strict operators (code.md §6.5). A string binds as text — so does
a string-carried scalar (a decimal such as `7.5`, a date), which is a string
scalar here; an int
binds as the SQL integer it is — on sqlite `sqlite3_bind_int64`, so
`typeof(?)` answers `integer` and no text is parsed back by the column's
affinity, and on postgres and mysql as its decimal text, which the server
converts by the parameter's context as it does a string's (cx-platform-db#8;
`db-047-sqlite-param-int-binds-an-integer`). Results still come back as
text (§1.3). A parameter may instead be declared absent with
`[param null=true]` — `name=` beside it names it in a refusal, its position
binds it — and it is bound as the backend's NULL on all three engines, so
`coalesce(:after, '')` answers every row and `:after IS NULL` is true, while a
`[param]` carrying `value=` beside `null=true` refuses `cx-err:CXER0100`
naming the parameter (RULED: DBNUL-1, DBLANE-1;
`db-036-sqlite-param-null-binds-sql-null`,
`db-136-pg-param-null-binds-sql-null`,
`db-236-mysql-param-null-binds-sql-null`,
`db-037-sqlite-param-null-beside-a-value-refuses`,
`db-137-pg-param-null-beside-a-value-refuses`,
`db-237-mysql-param-null-beside-a-value-refuses`).

Placeholder syntax is **engine-native**:

| Engine | Placeholders | Mechanism |
|---|---|---|
| sqlite | `?` (sqlite positional) | real `sqlite3_bind` parameter binding **[verified]** |
| postgres | `$1 … $N` | real `PQexecParams` binding, an absent parameter a NULL entry of `paramValues` **[verified]** (`db-112-pg-param-binding-strings`, `db-136-pg-param-null-binds-sql-null`) |
| mysql | `?` | real prepared-statement binding (`mysql_stmt_bind_param`), each value text and an absent one `MYSQL_TYPE_NULL` **[verified]** (`db-212-mysql-param-binding-strings`, `db-236-mysql-param-null-binds-sql-null`) |

A mysql statement with more `?` holes than parameters is refused
`cx-err:CXER1120` before the server reads the binds, with no state code
(`db-238-mysql-fewer-params-than-holes-refuses`); supplying params to a
statement without holes is engine-defined.

### §7.2 `sql-exec` result

```
[result changes=N last-rowid=M]
```

- sqlite: `changes` = affected-row count, `last-rowid` =
  `last_insert_rowid()`. Both are connection-cumulative engine values — a
  subsequent non-modifying statement reports the *previous* statement's
  values (e.g. `sql-exec` of a `SELECT` after an `INSERT` reports
  `changes=1 last-rowid=1`). **[verified]**
- postgres: `changes` = **returned row count** (not the affected count — the
  simple result API doesn't expose it; use `RETURNING` to get ids),
  `last-rowid` always `0` (postgres has no rowid). **[verified]**
  (`db-111-pg-exec-result-shape`).
- mysql: `changes` = `affected_rows()`, `last-rowid` = `last_id()`.
  **[verified]** (`db-211-mysql-exec-result-shape`).

### §7.3 `sql-query` result

```
[rows
  [row [id '1'] [name 'alice'] [score '9.5']]
  [row [id '2'] [name 'bob']   [score '7.0']]]
```

- One `[row]` element per result row, columns as child elements **in
  projection order**, element name = engine-reported column name, content =
  the value as a **single string scalar**. **[verified]**
- **Everything is text.** Numbers come back as their engine text form
  (sqlite REAL `7` → `'7.0'`); typed CX scalars are an acknowledged follow-up
  (spec-first, here).
- **SQL NULL flattens to `''`** — indistinguishable from an empty string in
  the result. **[verified]** Acknowledged limitation; a follow-up would need
  an absence channel per row.
- Empty result set → bare `[rows]`. **[verified]**
- **Unaliased expression columns keep the engine name verbatim**, e.g.
  `SELECT COUNT(*) …` → `[COUNT(*) '1']` — an element name that may not
  re-parse as written. **[verified]** AS-alias every computed column
  (`COUNT(*) AS n`). If the engine reports fewer column names than a row has
  values, surplus columns are named `col<i>` by position.
- Column names are taken from the engine's row/result metadata; for mysql
  they come via map iteration in insertion order **[inferred]**.

### §7.4 The mysql engine's two own statements (cx-platform-connector#27; RULED: STREAM-1, MYSQLCDC-1)

Two statements the mysql engine answers ITSELF rather than sends, because what
they read is not one SQL statement: `sync.md` §3.4.3's log reader needs them,
and they go through `sql-query` — one call, one envelope, one record — like
every other statement. **[verified]** (cx-platform-connector's
`connector_db_mysql.cxd`, connector-27-110..113, on the real-server step).

| Statement | Answers |
|---|---|
| `CX BINLOG ?, ?, ?` (file, position, most events; the holes optional) | the binary log read through the replication protocol (`COM_BINLOG_DUMP`, non-blocking: the read ends at the log's end) on a connection of its own, the session declaring the server's own checksum algorithm: one row per event, `n file pos next type data` — the file followed across `ROTATE`, where the event starts and where the next one does, its v4 type code, and its bytes past the 19-byte header as hex (a CRC32 footer included where the server logs one). The user needs `REPLICATION SLAVE`. |
| `CX SNAPSHOT <table> FOR <select>` | `<select>`'s rows, read with `<table>` held by `LOCK TABLES … READ`, at `time_zone '+00:00'`, with `SHOW BINARY LOG STATUS`'s file and position in the session variables `@cx_binlog_file` and `@cx_binlog_pos` the select may name; `UNLOCK TABLES` follows whether the read failed or not. The read lock waits for every open write of the table to end and admits none until the read is done, so the rows and the position meet exactly. A server with `log_bin` off is refused. The user needs `LOCK TABLES` on the table and `REPLICATION CLIENT`. |

---

### §7.5 `sql-exec-many` — one statement over many parameter rows (cx-platform-db#18)

`[$sql-exec-many HANDLE SQL ROWS]` runs one statement once a row over ROWS, a
sequence (a `(…)` literal, a `[?for]`'s answer) or an array whose every item
is a row: an array (or a sequence) of §7.1 parameters. Every row's parameters
are checked before any row runs — a parameter §7.1 refuses answers
`cx-err:CXER0100` naming its row and position, and a row that is not an array
of parameters refuses `cx-err:CXER0100` — so a refused operand runs nothing.
It answers `[result changes=N last-rowid=M rows=K]`: N the changes of every
row summed (§7.2's per-engine meaning), M the engine's last rowid after the
last row, K the rows run; an empty ROWS runs nothing (`changes=0 rows=0`). A
row the engine refuses stops the run there and answers §6's `CXER1120` with
§6.1's state code and `row=K`, its 1-based position: the rows before it have
run, the rows after it have not. The verb opens no transaction — the caller's
`BEGIN … COMMIT` (§9) is the unit of durable write, as with `sql-exec` — and
on sqlite the statement is prepared once and each row bound and stepped in the
engine, not one interpreted call a row
(`db-048-sqlite-exec-many-binds-each-row` … `db-053-sqlite-exec-many-a-comprehension-in-one-transaction`).

**Named rows (RULED: DECIDE-1 (4), cx-platform-connector#61).** A row may
instead be *named*: an element whose children are its fields, each `[NAME
VALUE]` (`[row [id 1] [name "a"]]` — the element's own name is not read), or a
map (`{id: 1 name: "a"}`), VALUE a §7.1 parameter. A named row binds by name:
each field to the statement's `:NAME` placeholder, wherever it stands and
however often, in any field order — so a page of records reaches the engine as
it is, with no array of parameters built a row. Every row of one call is of
one form, the first row's: a row of the other form refuses `cx-err:CXER0100`
naming it. Named rows bind `:name` placeholders only — a statement with a
positional one beside them (`?`, `?N`, a postgres `$N`) refuses
`cx-err:CXER0100` naming it. The checks run over every row before any row
runs, each refusal `cx-err:CXER0100` naming the row: a placeholder the row has
no field for, a field no placeholder names (a misspelt name is never dropped),
a field named twice, a field whose value §7.1 refuses (named by the field's
name). A field whose value is a bare null (`[row [note null]]`, `{note:
null}`) is an absent value and binds the backend's NULL, as `[param
null=true]` does — a record's null field reaches the engine as written
(`db-062-sqlite-exec-many-named-row-bare-null-binds-null`,
`db-150-pg-exec-many-named-row-bare-null-binds-null`,
`db-250-mysql-exec-many-named-row-bare-null-binds-null`; a positional row
still declares an absent parameter `[param null=true]`, DBNUL-1). A map's
declaration-only entry (`{note: ::string}`) is no field. On
sqlite each name is bound through the prepared statement's own parameter
names (`sqlite3_bind_parameter_index`); on postgres and mysql the statement's
`:name` placeholders are read once a call — outside quoted strings, quoted
identifiers and comments, the `::` of a cast never one — and rewritten to the
engine's own, one for each occurrence (`$k` on postgres, `?` on mysql: a
name used twice binds the same value twice, and postgres types each occurrence
by its own context — an INTEGER column and a `::text` cast — so one `$k` for a
name used in both would be refused, sqlstate 42P08), the fields laid in that
order. The answer, a refused row (`CXER1120`, `row=K`) and
the transaction are as for positional rows
(`db-054-sqlite-exec-many-named-rows-bind-by-name` …
`db-062-sqlite-exec-many-named-row-bare-null-binds-null`,
`db-149-pg-exec-many-named-rows`, `db-249-mysql-exec-many-named-rows`).

### §7.6 `sql-exec-page` — one page written in its own transaction (cx-platform-db#20)

`[$sql-exec-page HANDLE SQL ROWS]` writes ROWS, positional or named, as one
transaction in one call. It begins one (`BEGIN`), runs the rows exactly as
`[$sql-exec-many HANDLE SQL ROWS]` (§7.5) runs them, with the same checks,
the same prepared statement and the same refusals, and commits. It answers
§7.5's `[result changes=N last-rowid=M rows=K]`. A refused operand
(`CXER0100`) or a row the engine refuses (`CXER1120`, `row=K`) rolls the
transaction back and answers that refusal as §7.5 answers it. Nothing of the
page is written, the rows before the refused one included, and the handle is
outside a transaction after it. A BEGIN or COMMIT the engine refuses answers
§6's `CXER1120` for that statement; a refused COMMIT is rolled back. The table is then as `BEGIN` /
`[$sql-exec-many]` / `ROLLBACK` leaves it. A caller already inside a
transaction does not use this verb: its BEGIN would be refused (postgres,
sqlite) or would commit the open one (mysql). The verb is one interpreted call
in place of three; it costs no more instructions and no more bytes than they do
(`db-064-sqlite-exec-page-one-transaction`,
`db-065-sqlite-exec-page-costs-no-more-than-three-calls`,
`db-151-pg-exec-page-one-transaction`, `db-251-mysql-exec-page-one-transaction`).

ROWS may also be an **act**: an element whose element children are all named
`row`, at least one, beside nothing but scalars or text (the act's own name).
Its `[row]` children are the page, written and refused exactly as the same rows
handed as a sequence. Any other element is refused as before
(`db-066-sqlite-exec-page-takes-an-act`).

### §7.7 `sql-page-rows` — is this act a plain page? (cx-platform-connector#61)

`[$sql-page-rows ACT NEEDLES]` answers how many rows ACT holds, or `0` when ACT
is not an act of §7.6's shape or when its text holds one of NEEDLES, a sequence
of strings. The text is what `[$string ACT]` answers: every scalar and text leaf
in document order with nothing between two of them, so a needle that begins in
one value and ends in the next is found. Names and attributes are not in it. A
value whose text is not read in place (a secret, a sequence, an array) answers
`0` too: `0` says the act was not shown to be a plain page, and the caller
decides on the act itself. An empty needle is in every text. NEEDLES that is not
a sequence of strings is refused `CXER0100`.

It has no effect and takes no handle, so a caller asks it before it opens the
statement's envelope (a rate limit, a retry, a transaction). It builds no text
and costs no allocation a row (`db-067-page-rows-counts-a-plain-page`).

## §8. Redis command surface and RESP mapping

`redis-cmd` sends `WORD+` verbatim (each word a string scalar; a
non-string word raises `cx-err:CXER0100` naming the word — the same #524
strict boundary as the §7.1 bind parameters) and maps the RESP reply
recursively:

| RESP reply | CX value | Example **[verified]** |
|---|---|---|
| simple/bulk string, verbatim string | string scalar | `SET` → `'OK'`, `GET k1` → `'v1'` |
| integer, double, boolean, big number | **string** scalar of the printed value | `INCR n` → `'1'` |
| null | `null` | `GET nope` → `null` |
| array | `[list …]` | `LRANGE l 0 -1` → `[list 'a' 'b']` |
| set | `[set …]` | `SMEMBERS s` → `[set 'p' 'q']` |
| push message | `[push …]` | — |
| map (RESP3 map or flat pair array) | `[map [<key> <value>] …]` | `HGETALL h` → `[map [f1 'x'] [f2 'y']]` |
| error reply | `CXER1120 E_REDIS: <server message>` err value | `NOSUCHCMD` → `E_REDIS: ERR unknown command 'NOSUCHCMD'` |

Map keys become element names (scalar keys rendered to text; a non-scalar map
key degrades to the literal name `key`). Blob errors map to `CXER1120` like
error replies. The client speaks RESP over plain TCP (pure-V; the V fork
carries the RESP3 null-reply fix this layer needs).

---

## §9. Transactions

There are no transaction verbs. Transactions are **plain SQL through
`sql-exec` on one handle**, honored by the engine because one handle = one
connection:

```
[$sql-exec $db 'BEGIN']
[$sql-exec $db "INSERT INTO t VALUES ('in-tx')"]
[$sql-exec $db 'ROLLBACK']   [; table count back to 0 — verified ;]
```

**[verified]** on sqlite (BEGIN/ROLLBACK round trip observed). Nothing
auto-commits or auto-rolls-back at `sql-close` beyond the engine's own
disconnect behavior; error values do not unwind transactions. A `[?tx …]`
scope form would be a spec-first addition here.

A single statement that writes several rows is not a transaction, and what
such a statement leaves behind when the engine refuses one of its rows is the
**backend's** answer, not this layer's: sqlite's default conflict resolution
backs the refused statement's own rows out while everything written before it
stays (`db-031`), pg and mysql roll the failing statement back the same way
(`db-033`, `db-034`), and a conflict clause that resolves otherwise —
sqlite's `ON CONFLICT FAIL` — keeps the rows written before the refusal,
because the resolution is the engine's. Nothing here wraps a statement for
the caller: there is no implicit savepoint and no implicit `BEGIN` around a
write, so a caller who wants all-or-nothing puts the transaction above around the writes
(`db-032`). **[verified]** on sqlite, postgres and mysql
(`db-033-pg-refused-statement-rolls-back`,
`db-034-mysql-refused-statement-rolls-back`).

**One read transaction per `[par]` worker share** (RULED: SQLPAR-1,
cx-private#1936). On a `[par]` worker, the sqlite engine holds one implicit
read transaction per share: a plain read — a read-only `SELECT`, `WITH` or
`VALUES` — outside any transaction on a WAL-mode file opens a deferred
`BEGIN`, and the share's later plain reads on that handle read the same
snapshot. It is committed before any other statement on the handle (a write, a
`PRAGMA`, the caller's own `BEGIN` or `SAVEPOINT`, which then run exactly as
written), at `sql-close`, and when the worker's item ends, before its result
reaches the parent. It writes nothing, so it never blocks the worker's own
write. Off a `[par]` worker, on a file in any other journal mode, and on pg
and mysql, every statement stays autocommit; no open is ever `immutable=1` or
`mode=ro`. The reason is SQLite's: a WAL file's index lock lives in one shm
node per file per process, so k workers' autocommit reads, one read
transaction each, serialized on its mutex (cx-private#1923). **[verified]** on
sqlite (`db-041`, `db-042`, `db-043`, `db-044`).

---

## §10. Columnar file I/O (`-d cx_arrow_files`) — adjacent surface

The Arrow/Parquet gate is part of the same external-engines milestone but is
**not** a CX-language verb surface. It lives at the CLI and library layer:

- `cx table dump FILE --to=parquet|arrow [--output=F]` and
  `cx table load F --from=parquet|arrow --to=cx` convert between CX `[table[…]]`
  blocks and Parquet / Arrow IPC files.
- The `cx` binary itself stays Arrow-free: it `dlopen`s `libcx_arrow`
  (resolved via `$CX_ARROW_LIB`, next to the binary, `target/`, `../lib`) only
  when parquet/arrow is requested. `libcx_arrow` must itself be built with
  `-d cx_arrow_files` (links user-supplied `libarrow`/`libparquet` via a C++
  shim; connectivity model — not bundled, same philosophy as the DB engines).
- Honest failure modes, both **[verified]**:
  - lib present but built without the flag →
    `libcx_arrow lacks native parquet support — rebuild it with -d cx_arrow_files`;
  - lib absent →
    `cannot load <lib> (set CX_ARROW_LIB or build lib-arrow-files): dlopen(…)`.

Errors here are CLI stderr + exit status, not CX err values — this surface
never enters evaluation. Full contract (C ABI, framed `data_bin` bytes, type
mapping) belongs to the columnar/table spec track (`cxstore_columnar_backend.md`
neighborhood), not this one; it is listed here so the `-d cx_arrow_files` flag
has a named owner.

---

## §11. Deviations from the approved `modules/sqlite.md`

`spec/03-approved/modules/sqlite.md` (owner-locked; **not** edited by this
draft) describes an **older, different design** that never shipped. The
conflict, crisply:

| Aspect | approved `modules/sqlite.md` | shipped (this spec) |
|---|---|---|
| Activation | `[?lib 'sqlite']` module, `sqlite:` prefix | bare builtins, no module, no import |
| Function surface | `sqlite:open/close/select/execute/prepare/bind/step/finalize/transaction` | `sql-open/sql-exec/sql-query/sql-close` (engine-neutral, scheme-dispatched) |
| Open options | flags map (`read-only`, `wal`, `foreign-keys`, `busy-timeout-ms`) | none — URL only |
| Query results | `arrow-stream` handoff (chunked Arrow C-Data), typed columns | inline CX `[rows [row [col 'text']]]`, all text |
| Prepared statements | first-class (`sqlite-stmt`, pure `bind`) | none |
| Transactions | `sqlite:transaction` wrapping verb | plain SQL `BEGIN`/`COMMIT`/`ROLLBACK` |
| Purity/effects model | per-function purity classes, `CXER0233` refusal | capability gate at open only |
| Error codes | dedicated band `CXER4200..4209`, `$err:vendor-code` | reused store/effect bands `CXER0100/0271/1100/1101/1120` |
| Threading | thread-local handles (ABI class H) | process-global registry, no thread contract |
| Conformance | `conformance/module_sqlite.txt` (never existed) | `conformance/platform/db.cxd` + gated V tests (§12) |

Practically nothing of the approved design shipped; the shipped layer is also
*wider* (postgres/mysql/redis) and *shallower* (no streams, no statements,
no types) than the approved one.

**Owner decision — TAKEN: (a) adopt-shipped (owner, 2026-07-11, #294):**
this spec is the normative reference for the shipped surface;
`modules/sqlite.md` is retired to a tombstone pointing here. The Arrow-stream
design it described remains available as a future typed-results follow-up
riding the existing `libcx_arrow` C-Data bridge — spec-first if pursued.
The rejected alternative, for the record, was *(b) reconcile-to-old*:
implementing the old module design (module activation, typed Arrow streams,
statement objects, a dedicated error band) — large, sqlite-only, and it would
have rebuilt a live, field-used surface to match a design that never shipped.

---

## §12. Conformance and testing

The fixture runner's gate toggle (`conformance/gates.cxd` `gate=`) is
**static** — it cannot condition a case on the `-d` flags the binary under
test was built with. So the corpus splits by build-dependence:

- **Build-independent cases → fixtured**, `conformance/platform/db.cxd`
  (enforced; entry in `gates.cxd`): operand-kind `CXER0100` at
  `sql-open`/`sql-close`, arity `CXER0108` at all four SQL verbs (#305),
  unknown-handle `CXER1120` at `sql-exec`/`sql-query`,
  idempotent-null `sql-close`. These were verified to produce **identical**
  output on an engine-less build and a `-d cx_db_sqlite -d cx_db_redis` build,
  and the suite's detection power was proven red/green before landing.
- **Default-engine cases → fixtured since #520** (`db.cxd` 010+): the gate
  compiles the suite with the default `CX_ENGINES`, so the sqlite success
  lifecycle, `sql-exec` result shape, §7.1 param binding (string success +
  non-string→`''`), the malformed-empty-path `CXER1101`, the now-deterministic
  `CXER0271` open denial, and the redis offline guard sweep (arity, operand,
  unknown-handle, denial) run as enforced fixtures. An engine-free override
  build (`CX_ENGINES=''`) is expected red on these cases — a non-default
  configuration, like a `CX_GC` override.
- **pg/mysql cases → fixtured against a real server** (RULED: DBLANE-1,
  DBSRV-1): `conformance/platform/db_postgres.cxd` and `db_mysql.cxd` twin
  every case of `db.cxd` that reaches an engine, opening
  `CX_DB_POSTGRES_URL` / `CX_DB_MYSQL_URL` against the server the real-server
  step starts (`tooling/db_real.cx`) — the lifecycle
  (`db-110-pg-open-exec-query-close`, `db-210-mysql-open-exec-query-close`),
  param binding, error/state-code and transaction-rollback cases among them.
  A module above this one that executes against the backends grades its own
  cases on the SAME servers through the same driver, each named as an
  `ENGINE=FILE` argument (RULED: 1455-a): the connector kit's `kind=db` walk,
  its declared isolation level and its state-code classification
  (cx-platform-connector's `connector_db_postgres.cxd`, `connector-370`,
  `connector-371`, and `connector_db_mysql.cxd`, `connector-380`,
  `connector-381`), passed by cx's `make test-db-real`.
- **Redis success cases → NOT fixtured** (would be always-red on the default
  build without a live server): `$if`-gated V tests — `vcx/code/sql_test.v`
  (in-memory sqlite exec/query matrix) is the pattern; engine files with
  live-server needs (redis) follow the store backends' env-gated live-test
  precedent.
- **Live evidence for this spec** (recorded 2026-07-10, worktree build
  `-d cx_db_sqlite -d cx_db_redis` + engine-less installed build): sqlite
  full lifecycle (open/create/insert-with-params/query/close), NULL→`''`,
  empty `[rows]`, verbatim expression column names, param binding incl. the
  non-string→`''` edge, BEGIN/ROLLBACK, use-after-close, capability denial
  and grant paths, handle numbering; redis against an ephemeral local server
  (SET/GET/INCR/RPUSH+LRANGE/HSET+HGETALL/SADD+SMEMBERS, null, error reply,
  dial failure, capability denial); no-engine `CXER1100` and
  `no callable "redis-open"` on the engine-less build; both `cx table`
  parquet/arrow honest-error paths.

The SQL-verb arity cases (`CXER0108`, §6) are fixtured in `db.cxd`
(`db-006..db-009`); the redis arity guards are fixtured in `db.cxd`
(`db-016+`) since the default build carries `-d cx_db_redis` (#520) — they
had previously been live-verified only, on the gated build alongside the
sweep (#305).

§6.1's state-code attribute is fixtured as one case per backend:
`db-024-sqlite-runtime-state-code` (`sqlite=` and its `sqlstate=` class) is
`gate=enforced` in `db.cxd`, and `db-025-redis-runtime-state-code` (`redis=`)
stays `gate=advisory` there — it needs the live redis server this corpus
otherwise keeps out. `db-026-pg-runtime-state-code` and
`db-027-mysql-runtime-state-code` (`sqlstate=`), advisory in `db.cxd` while no
server ran, moved out to `db_postgres.cxd` / `db_mysql.cxd` under their own
ids, `gate=enforced` against the real-server step (RULED: DBLANE-1); `db.cxd`
no longer carries them. `db-025` is the one case still advisory.

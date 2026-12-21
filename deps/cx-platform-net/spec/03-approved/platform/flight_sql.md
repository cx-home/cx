# `$flight-sql-query` — the Arrow Flight SQL client

```cx
[module-meta name=flight-sql ring=2 tier=B status=current
  [standard ref='Arrow Flight RPC' title='Apache Arrow Flight (Flight.proto)']
  [standard ref='Arrow Flight SQL' title='Apache Arrow Flight SQL (FlightSql.proto)']
  [standard ref='Arrow IPC' title='Arrow columnar format — the IPC streaming format']
  [standard ref='RFC 7540' title='HTTP/2']]
```

**Status:** Current — the whole of **cx-private#1096** (pieces one, two and three) under **RULED: 1096-1 … 1096-5**
(Fable, 2026-09-10, under the owner's delegation; the scope letter is the owner's
**1097-a/1097-b**: "scoped NOW to the ADBC / Arrow-IPC path already in the tree,
with a live consumer in the same landing"). Code: `vcx/cxnet/flight_sql.v` (the
client and its HTTP/2 transport), `vcx/cxnet/flight_proto.v` (the Flight messages),
`vcx/cxnet/flight_ipc.v` (the Arrow IPC stream reader), `vcx/cxnet/flight_ipc_write.v`
(the writer one parameter row needs), `vcx/cxnet/flight_session.v` (sessions and
transactions). Corpus:
`conformance/platform/net.cxd` net-080 … 092 (the offline surface) and
`vcx/tests/flight_sql_live_test.v` (the loopback endpoint).

## §1. The verb

```cx
[$flight-sql-query URL QUERY OPTS?]
  -> [rows [schema [field name= type= nullable=] …] [row [<column> value] …] …]
```

| Argument | Value |
|---|---|
| `URL` | a Flight location: `grpc://host:port`, `grpc+tcp://host:port` (the same), `grpc+tls://host:port` |
| `QUERY` | the SQL statement, sent as `CommandStatementQuery` in `google.protobuf.Any` |
| `OPTS` | a map; every key optional — `username`, `password` (the Handshake, §3), `token` (a bearer already held), `read-deadline` (ms, default 30000), `verify` (the TLS certificate check of a `grpc+tls` dial, default `true`) |

One call is one statement: **GetFlightInfo** with a `CMD` descriptor carrying the
statement, then **DoGet** on each endpoint's ticket. An endpoint naming no
location, the dialed URL, or Flight's `arrow-flight-reuse-connection://` is read on
the call's connection; an endpoint at ANOTHER location is dialed there — its URL
charged `net` like the first — under the same credential.

```cx
[$flight-sql-exec URL SQL OPTS?]       -> [result changes=N]
[$flight-sql-catalog URL WHAT OPTS?]   -> [rows [schema …] [row …] …]
```

`$flight-sql-exec` is `$sql-exec`'s counterpart: **DoPut** with a `CMD` descriptor
carrying `CommandStatementUpdate` and no batch, answered by one `PutResult` whose
`app_metadata` is a `DoPutUpdateResult` — its `record_count` is `changes=`.
`$flight-sql-catalog` reads Flight SQL's catalog metadata through the same
GetFlightInfo + DoGet: WHAT is `catalogs` (`CommandGetCatalogs`), `schemas`
(`CommandGetDbSchemas`; OPTS `catalog:`, `schema-pattern:`) or `tables`
(`CommandGetTables`; `catalog:`, `schema-pattern:`, `table-pattern:`,
`table-types:` a sequence of strings), and the rows are the command's fixed
schema (FlightSql.proto). `CommandGetSqlInfo` is not a WHAT: its value column is a
dense union, outside §2's type set. The answer is `$sql-query`'s shape (db_access.md §6) — `[rows [row …]]`,
columns in schema order — with a leading `[schema]` naming each column, its type
and whether it may be null, so an empty result still says what it would have held.

### §1a. Parameters, sessions and transactions

`params:` (OPTS of `$flight-sql-query` and `$flight-sql-exec`) — a value or a
sequence of them, in order — makes the statement a **prepared statement**, created,
bound and closed within the call: `CreatePreparedStatement` (DoAction) answers the
handle and the server's parameter schema; the parameters travel as ONE Arrow IPC
row (a Schema and a RecordBatch, `flight_ipc_write.v`) on a DoPut whose descriptor
carries `CommandPreparedStatementQuery` (binding them for the GetFlightInfo + DoGet
that follows — a `DoPutPreparedStatementResult` naming a new handle is used) or
`CommandPreparedStatementUpdate` (executing the statement: its
`DoPutUpdateResult` is `changes=`); `ClosePreparedStatement` releases it. Each
value is encoded as the server's parameter schema types its column — or, where the
server declares none, as its own CX type maps under §2. A count that disagrees
with the schema, or a value the column's type cannot hold, is `CXER0100`.

A transaction spans calls, so it needs a connection that outlives one — the
`$sql-open` shape (db_access.md §2):

```cx
[$flight-sql-connect URL OPTS?]   -> [flight-sql handle=N url=URL]
[$flight-sql-begin H]             -> H   (BeginTransaction)
[$flight-sql-commit H]            -> null (EndTransaction COMMIT)
[$flight-sql-rollback H]          -> null (EndTransaction ROLLBACK)
[$flight-sql-close H]             -> null (an open transaction rolls back first)
```

A session `H` stands in for the URL in `$flight-sql-query`, `$flight-sql-exec` and
`$flight-sql-catalog`: the call runs on the session's connection with its
credential, and while a transaction is open every statement carries its
`transaction_id` (`CommandStatementQuery`, `CommandStatementUpdate` and
`ActionCreatePreparedStatementRequest` field 2). `connect` charges `net` on the URL;
the session verbs take no capability of their own (db_access.md §5: the authority
was taken at open). An unknown or closed session is `CXER1120`, as are a `begin` on
a session with a transaction open and a `commit`/`rollback` with none.

## §2. Values: the Arrow types this reader maps (RULED: 1096-2)

The IPC reader is V, in the default build, and maps **exactly the type set
cx-core-data's `arrow.v` maps onto CXCol** — a value lands as the TYPED scalar its
column carries, and a null as the column element with no value (`[customer]`):

| Arrow | `type=` | CX value |
|---|---|---|
| Int, signed, 8/16/32/64 bits | `int8` … `int64` | int |
| FloatingPoint DOUBLE | `float64` | float |
| Bool | `bool` | bool |
| Utf8 | `utf8` | string |
| Binary | `binary` | bytes |
| Date, DAY | `date32` | date |
| Timestamp, NANOSECOND, `UTC` | `timestamp-ns-utc` | datetime |

Any other Arrow type — unsigned, float32/16, decimal, date64, a timestamp of another
unit or zone, a nested, dictionary-encoded or view column — refuses `CXER1120`
NAMING the column and its type, as does a compressed record-batch body or a
big-endian schema: never a partial table. The flatbuffer decoder covers Arrow's
`Message` / `Schema` / `Field` / `RecordBatch` metadata only — a reader for that
fixed subset, not a flatbuffers runtime.

## §3. Authentication

`username` and `password` run Flight's **Handshake** on both of its paths at
once: the call carries `authorization: Basic base64(username:password)` (the
header path Dremio reads) and Flight's `BasicAuth` message as the
HandshakeRequest payload (the path Arrow's own servers read). The server's answer
says which it took: an `authorization` response header (a bearer token) is carried
as `authorization` by every later call; a HandshakeResponse payload (a token) is
carried as `auth-token-bin`, gRPC's binary metadata, base64 on the wire. `token`
skips the Handshake and sends `authorization: Bearer <token>`. A server answering
neither refuses `CXER1120`.

## §4. Transport

One HTTP/2 connection per call, cleartext or TLS through net.md's own dial
(`net-dial-tcp` / `net-dial-tls`, so the §4.5 SSRF guard and the deny set apply as
they do to any socket), over this module's HTTP/2 framing and HPACK
(`h2_frame.v`, `hpack.v`) as libraries (RULED: 1096-3). Each Flight call is one
stream; the client advertises a 2³¹−1 stream window, opens the connection window
to match, and hands both back as DATA arrives, so a DoGet of any size never stalls
on flow control. A gRPC message larger than 256 MiB, a compressed gRPC message
(the client negotiates identity only) or a frame over net.md's 1 MiB cap refuses.

**TLS today offers no ALPN.** net.md's TLS client does not yet send an ALPN list,
and a gRPC server that requires `h2` by ALPN refuses the handshake; `grpc+tls`
reaches a server that does not.

## §5. Capability and errors

The capability is `net`, charged on the URL at the effect point before any dial,
as `$sql-open` charges a networked URL. Like `$sql-open`, the verb is registered
impure and carries no security.md §2.1 mirror row: that table is NORMATIVE and
CLOSED (RULED: tables-1a), and its row lands with the spec.

| Code | When |
|---|---|
| `CXER0108` `E_ARG` | no URL or no query |
| `CXER0100` `E_OPERAND_KIND` | a URL, query or options value of the wrong kind — before the capability |
| `CXER0271` `E_CAP_DENIED` | no `net` grant for the URL; the dial's own denials (`CXER0271`, `CXER4504`) pass through |
| `CXER1101` `E_STORE_BACKEND_UNREACHABLE` | not a Flight location, no port; a dial that failed, a write, a connection closed before a call's trailer (db_access.md §6's connect class) |
| `CXER1120` `E_FLIGHT_SQL` | everything at run time: a non-OK gRPC status — the err carries `grpc-status=N`, the server's own code, as a db error carries its state code — a malformed reply, an endpoint at another location, an Arrow type outside §2 |

## §6. What this client does not do

`CommandGetSqlInfo`: its value column is a dense union, outside §2's type set by
RULED: 1096-2, so it is not a `$flight-sql-catalog` WHAT. DoPut of record batches
for ingest (`CommandStatementIngest`) and batches of several parameter rows. TLS
ALPN (cx-platform-net#9). The recorded wire bytes of a real Dremio (1096-1's
oracle) are graded when they are checked in with their provenance; until then the
loopback endpoint's Arrow IPC is written by an encoder of the test's own, so the
reader is graded against bytes it did not write.

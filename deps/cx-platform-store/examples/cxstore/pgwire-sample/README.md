# A cx store in DBeaver (or psql) — the sample store

The store daemon's Postgres wire listener (`[pgwire …]`, store.md §6.6) lets
any PostgreSQL client read a cx store: DBeaver's navigator lists the database,
the `public` schema, every table and its typed columns from the standard
`pg_catalog`, and the SQL editor runs the store's SQL facade. This example
builds a small store and serves it on loopback with one read-only user.

## Start it

```sh
cd examples/cxstore/pgwire-sample
export CX_PGSAMPLE_PASSWORD='pick-a-password'   # the reader's password; never written to a file
sh run.sh                                       # first run seeds ./sample-data; Ctrl-C stops
```

`run.sh` uses `cx` on `PATH` (`CX=/path/to/cx sh run.sh` for another build),
seeds `./sample-data/store` with [`seed.cx`](seed.cx) the first time, writes
`./sample-data/service.cx` and runs `cx store-serve` in the foreground. It
binds `127.0.0.1` only; `PGPORT` (default 55432) moves the listener.

| table       | rows | columns                                                                 |
|-------------|------|-------------------------------------------------------------------------|
| `customers` | 60   | `id` bigint, `name` text, `city` text, `vip` boolean, `credit` numeric |
| `products`  | 40   | `sku` text, `name` text, `category` text, `price` numeric, `in_stock` boolean, `stock` bigint |
| `orders`    | 320  | `id`, `customer_id` bigint, `sku` text, `qty` bigint, `total` numeric, `paid` boolean, `region` text, `day` bigint |

## Connect DBeaver

*Database → New Database Connection → PostgreSQL*, with the stock driver and
default settings:

| field    | value                                    |
|----------|------------------------------------------|
| Host     | `127.0.0.1`                              |
| Port     | `55432`                                  |
| Database | `sample`                                 |
| Username | `reader`                                 |
| Password | the value of `CX_PGSAMPLE_PASSWORD`       |
| SSL      | off (loopback)                           |

No driver properties are needed: the listener answers the JDBC driver's
metadata queries from `pg_catalog`, and the binary formats the driver switches
to for a statement it has run five times (`int8`, `numeric`, …). If a driver
build ever reports `0A000 … binary`, set the driver properties
`prepareThreshold=0` and `binaryTransfer=false` (*Edit Connection → Driver
properties*) and say which column failed in cx-platform-store#92.

*Test Connection* answers; expand **sample → Schemas → public → Tables** and a
table's **Columns**; a table's **Data** tab shows its rows. The `reader`
principal holds a `read` grant only: an edit in the data tab answers
`42501 permission denied`.

## psql

```sh
PGPASSWORD="$CX_PGSAMPLE_PASSWORD" psql "host=127.0.0.1 port=55432 dbname=sample user=reader sslmode=disable"
```

`\l`, `\dn`, `\dt` and `\d orders` answer from the same catalog.

## The SSL sample

[`run-ssl.sh`](run-ssl.sh) serves the same store over SSL. The first time it
runs, it makes a self-signed certificate for `localhost` / `127.0.0.1` in
`./sample-data/tls/` with one `openssl` command and adds the daemon's
`[tls cert=… key=…]` to the config. When a client asks for SSL, the listener
upgrades the session to TLS. Stop `run.sh` first, because the two scripts share
the store and the ports.

```sh
export CX_PGSAMPLE_PASSWORD='pick-a-password'
sh run-ssl.sh          # prints the connection fields; Ctrl-C stops
```

**DBeaver:** use the same connection as above. On the **SSL** tab, tick
**Use SSL** and set **SSL mode** to `require`. *Test Connection* answers. To have
the client check the certificate as well, set the SSL mode to `verify-full` and
**Root certificate** to `sample-data/tls/cert.pem`.

**psql:**

```sh
PGPASSWORD="$CX_PGSAMPLE_PASSWORD" psql "host=127.0.0.1 port=55432 dbname=sample user=reader sslmode=require" -c '\conninfo'
```

Expected output:

```
You are connected to database "sample" as user "reader" on host "127.0.0.1" at port "55432".
SSL connection (protocol: TLSv1.3, cipher: TLS_AES_256_GCM_SHA384, compression: off)
```

With `sslmode=verify-full sslrootcert=sample-data/tls/cert.pem`, psql also
checks the certificate and prints the same two lines. Every query below gives
the same answers over SSL.

## Queries to try (SQL editor or psql)

```sql
SELECT * FROM orders LIMIT 10;

SELECT id, customer_id, total FROM orders WHERE region = 'west' AND paid = true ORDER BY total DESC LIMIT 5;

SELECT name, city, credit FROM customers ORDER BY credit DESC LIMIT 5;

SELECT region, count(*) AS n, sum(total) AS revenue FROM orders GROUP BY region ORDER BY revenue DESC;

SELECT o.id, c.name, o.sku, o.total
FROM orders o JOIN customers c ON c.id = o.customer_id
WHERE o.id <= 5 ORDER BY o.id;
```

Expected: 320 orders split 80 per region; `east` revenue 13437.6, `west`
14157.6, `south` 12077.6, `north` 10877.6; order 1 is customer `Ivo Park`,
total 151.98.

## What the listener does not do

The SQL editor runs the facade's SELECT subset (store.md §6.6) and single-record
INSERT / UPDATE / DELETE for a principal with a write grant (none here).
`pg_catalog` relations a cx store has nothing for (indexes, constraints,
functions, views) answer zero rows; SQL the catalog engine cannot read answers
an error and the session stays usable.

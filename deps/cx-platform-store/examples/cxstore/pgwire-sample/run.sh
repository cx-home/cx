#!/bin/sh
# run.sh — the sample store over the Postgres wire listener (cx-platform-store#92,
# store.md §6.6): builds a small store (seed.cx: customers, products, orders —
# 420 rows) the first time, then serves it to DBeaver, psql or any PostgreSQL
# driver on LOOPBACK ONLY, with ONE read-only user.
#
#   export CX_PGSAMPLE_PASSWORD='choose-one'     # the reader's password (never in a file)
#   sh run.sh                                    # Ctrl-C stops the daemon
#
# Settings (environment, all optional):
#   CX      the cx binary                      (default: cx on PATH)
#   DIR     where the store and config live    (default: ./sample-data)
#   PGPORT  the Postgres listener's port       (default: 55432)
#   HTTPPORT / XSPPORT  the daemon's health and XSP ports (default: 55480 / 55481)
#   SERVE_FLAGS  extra store-serve flags (e.g. --exit-on-stdin-eof for scripted runs)
set -eu
CX=${CX:-cx}
HERE=$(cd "$(dirname "$0")" && pwd)
DIR=${DIR:-$(pwd)/sample-data}
PGPORT=${PGPORT:-55432}
HTTPPORT=${HTTPPORT:-55480}
XSPPORT=${XSPPORT:-55481}
: "${CX_PGSAMPLE_PASSWORD:?set CX_PGSAMPLE_PASSWORD to the password the client will use}"

mkdir -p "$DIR"
if [ ! -e "$DIR/store" ]; then
  "$CX" --allow-read --allow-write --allow-env "$HERE/seed.cx" "file://$DIR/store"
fi

# The read-only user: every query the reader sends is a `read` decision of the
# XSP profile's grants (store.md §6.4), so the daemon carries an XSP identity
# (loopback, a throwaway demo seed — never a real key) and one grant with
# caps="read". The reader cannot INSERT / UPDATE / DELETE (42501).
export CX_PGSAMPLE_XSP_SEED=${CX_PGSAMPLE_XSP_SEED:-4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb}
READER=did:key:z6MkpgSampleReader00000000000000000000000000000
cat > "$DIR/service.cx" <<EOF
[cxstore-service
  [bind addr="127.0.0.1:$HTTPPORT"]
  [stores [store name="sample" url="file://$DIR/store"]]
  [xsp enabled=true addr="127.0.0.1:$XSPPORT"
    [identity did="did:key:z6MkiaMbhXHNA4eJVCCj8dbzKzTgYDKf6crKgHVHid1F1WCT" seed-env="CX_PGSAMPLE_XSP_SEED"]
    [grants [grant did="$READER" caps="read"]]]
  [pgwire enabled=true addr="127.0.0.1:$PGPORT" auth=scram-sha-256
    [user name=reader password-env=CX_PGSAMPLE_PASSWORD principal="$READER"]]]
EOF

cat <<EOF

  cx sample store — connect with DBeaver (Database > New Database Connection > PostgreSQL):
    Host:      127.0.0.1
    Port:      $PGPORT
    Database:  sample
    Username:  reader
    Password:  the value of CX_PGSAMPLE_PASSWORD in this shell
    SSL:       off (loopback)
    Driver properties: none needed (stock PostgreSQL JDBC driver)

  psql:  PGPASSWORD="\$CX_PGSAMPLE_PASSWORD" psql "host=127.0.0.1 port=$PGPORT dbname=sample user=reader sslmode=disable"

  Tables: customers (60 rows), products (40), orders (320). Ctrl-C stops the daemon.

EOF
exec "$CX" store-serve --config "$DIR/service.cx" --allow-read --allow-write --allow-eval \
  --allow-net=127.0.0.1 --allow-env ${SERVE_FLAGS:-}

#!/bin/sh
# run-ssl.sh — the SAME sample store as run.sh, served over SSL (TLS): the
# Postgres wire listener answers a client's SSLRequest with 'S' and upgrades the
# session with the daemon's [tls] certificate (store.md §6.6). The first run
# makes a self-signed certificate for localhost / 127.0.0.1 with one openssl
# command (./sample-data/tls/); the store itself is the one seed.cx builds.
#
#   export CX_PGSAMPLE_PASSWORD='choose-one'     # the reader's password (never in a file)
#   sh run-ssl.sh                                # Ctrl-C stops the daemon
#
# Same settings as run.sh (CX, DIR, PGPORT, HTTPPORT, XSPPORT, SERVE_FLAGS).
# Run one of run.sh / run-ssl.sh at a time: they share the store and the ports.
set -eu
CX=${CX:-cx}
HERE=$(cd "$(dirname "$0")" && pwd)
DIR=${DIR:-$(pwd)/sample-data}
PGPORT=${PGPORT:-55432}
HTTPPORT=${HTTPPORT:-55480}
XSPPORT=${XSPPORT:-55481}
: "${CX_PGSAMPLE_PASSWORD:?set CX_PGSAMPLE_PASSWORD to the password the client will use}"

mkdir -p "$DIR/tls"
if [ ! -e "$DIR/store" ]; then
  "$CX" --allow-read --allow-write --allow-env "$HERE/seed.cx" "file://$DIR/store"
fi

# A self-signed certificate (RSA 2048, SHA-256, 365 days) naming localhost and
# 127.0.0.1, so a client that verifies the host (sslmode=verify-full) accepts it
# when given cert.pem as its root.
if [ ! -e "$DIR/tls/cert.pem" ]; then
  openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 365 \
    -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" \
    -keyout "$DIR/tls/key.pem" -out "$DIR/tls/cert.pem" 2>/dev/null
  chmod 600 "$DIR/tls/key.pem"
fi

# The same read-only user as run.sh (see there); the one difference is [tls].
export CX_PGSAMPLE_XSP_SEED=${CX_PGSAMPLE_XSP_SEED:-4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb}
READER=did:key:z6MkpgSampleReader00000000000000000000000000000
cat > "$DIR/service-ssl.cx" <<EOF
[cxstore-service
  [bind addr="127.0.0.1:$HTTPPORT"]
  [tls cert="$DIR/tls/cert.pem" key="$DIR/tls/key.pem"]
  [stores [store name="sample" url="file://$DIR/store"]]
  [xsp enabled=true addr="127.0.0.1:$XSPPORT"
    [identity did="did:key:z6MkiaMbhXHNA4eJVCCj8dbzKzTgYDKf6crKgHVHid1F1WCT" seed-env="CX_PGSAMPLE_XSP_SEED"]
    [grants [grant did="$READER" caps="read"]]]
  [pgwire enabled=true addr="127.0.0.1:$PGPORT" auth=scram-sha-256
    [user name=reader password-env=CX_PGSAMPLE_PASSWORD principal="$READER"]]]
EOF

cat <<EOF

  cx sample store over SSL — DBeaver (Database > New Database Connection > PostgreSQL):
    Main tab:  Host 127.0.0.1   Port $PGPORT   Database sample   Username reader
               Password: the value of CX_PGSAMPLE_PASSWORD in this shell
    SSL tab:   [x] Use SSL    SSL mode: require
               (or SSL mode verify-full with Root certificate: $DIR/tls/cert.pem)

  psql:  PGPASSWORD="\$CX_PGSAMPLE_PASSWORD" psql "host=127.0.0.1 port=$PGPORT dbname=sample user=reader sslmode=require"
  check: PGPASSWORD="\$CX_PGSAMPLE_PASSWORD" psql "host=127.0.0.1 port=$PGPORT dbname=sample user=reader sslmode=verify-full sslrootcert=$DIR/tls/cert.pem" -c '\\conninfo'

  Tables: customers (60 rows), products (40), orders (320). Ctrl-C stops the daemon.

EOF
exec "$CX" store-serve --config "$DIR/service-ssl.cx" --allow-read --allow-write --allow-eval \
  --allow-net=127.0.0.1 --allow-env ${SERVE_FLAGS:-}

#!/bin/sh
# reference/connectors/file-drop/scenario/run.sh — the file-drop connector end
# to end over TWO real loopback servers: sftp and FTPS, one feature
# (reference/connectors/README.md §2.4, §5.1, §5.5; connector.md §3.13, §3.14;
# RULED: 1430-f, 1430-e; cx-private#1814 §8, #1471).
#
# THE GRADING UNIT. `make scenarios` here and the front door's
# `verify-examples` run this from its own directory with $CX bound to the
# binary they measured; it passes when the merged stdout+stderr equals
# expected.txt byte for byte. The exit code is echoed into the output, so a
# refusal is an asserted answer.
#
# WHAT RUNS. A throwaway loopback certificate for the FTPS server (openssl,
# into ./var, removed on exit — the client pins it as its only CA), then ONE
# process, drop.cx, because the mocks are the protocol modules' in-process
# test servers and live only as long as the process that booted them.
#
# THE GRANTS. `--allow-net=127.0.0.1` is the exact loopback grant — a bare
# --allow-net does not reach 127.0.0.0/8 (net.md §4.5; README §5.2) — and it
# names no port because both servers pick theirs; `--allow-read`/`--allow-write`
# are the certificate files and the sealed credential store; `--allow-random`
# and `--allow-subprocess` seal the password under a mode-0600 fixture key;
# `--allow-env` and `--allow-clock` are the kit's binding and budget reads.
set -u
CX="${CX:-cx}"
GRANTS='--allow-read --allow-write --allow-env --allow-random --allow-subprocess --allow-clock --allow-net=127.0.0.1'

say() { printf '%s\n' "${1-}"; }

trap 'rm -rf ./var' EXIT
rm -rf ./var && mkdir ./var

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
	-subj '/CN=localhost' -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' \
	-keyout ./var/drop-key.pem -out ./var/drop-cert.pem >/dev/null 2>&1
rc=$?
say '$ openssl req -x509 …                       # a throwaway loopback certificate for the FTPS server'
say "exit=$rc"

say
say '$ cx drop.cx                                  # two servers, one feature: walk, fetch, capture twice, refuse, audit'
OUT="$("$CX" $GRANTS drop.cx 2>&1)"
rc=$?
printf '%s\n' "$OUT" | "$CX" fmt 2>/dev/null || printf '%s\n' "$OUT"
say "exit=$rc"

say
say 'exit=0'

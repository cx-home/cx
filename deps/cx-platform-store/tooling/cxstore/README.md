# cxstore service (Phase 2, #105)

`cx store-serve` runs the single-node CXStore service: a multi-threaded store-wire
daemon over the Phase-1 embedded store. See
`spec/03-approved/misc/cxstore_service_tier_phase2.md` for the full design.

## Run

```sh
cx store-serve --config /etc/cxstore/cxstore.service.cx --allow-net
```

- Config is a CX document (`cxstore.service.cx`, see the sample here); invalid
  config fails fast with a structured diagnostic and a non-zero exit.
- `--allow-net[=host:port]` grants the network capability to bind (deny-by-default).
- Graceful shutdown: `SIGTERM`/`SIGINT` stops accepting, drains in-flight
  requests, then exits 0.
- Single store mount per daemon (multi-store-per-daemon arrives with the authZ
  sub-area's store-name routing).

## Readiness probe

```sh
cx store-health --url http://127.0.0.1:8443/cx-store/v1/ready   # exit 0 iff accepting
```

## systemd (Type=notify)

Install `cxstore.service` to `/etc/systemd/system/`, the config to
`/etc/cxstore/cxstore.service.cx`, then `systemctl enable --now cxstore`. The
daemon signals `READY=1` once bound (sd_notify).

## Docker

`docker build -t cxstore .` (copy a built `cx` binary alongside the Dockerfile
first). The image's `HEALTHCHECK` runs `cx store-health` against `/ready`.

## Smoke test (loopback)

```sh
PORT=18760
printf '[cxstore-service [bind addr="127.0.0.1:%s"] [stores [store name="docs" url="mem://docs"]]]' "$PORT" > /tmp/svc.cx
cx store-serve --config /tmp/svc.cx --allow-net=127.0.0.1:$PORT &
DPID=$!; sleep 1
curl -s http://127.0.0.1:$PORT/cx-store/v1/health     # [health [status "ok"]]
curl -s http://127.0.0.1:$PORT/cx-store/v1/ready      # [ready [accepting true] [draining false]]
H=$(curl -s -X POST --data-binary '[doc [title "hi"]]' http://127.0.0.1:$PORT/cx-store/v1/put)
curl -s -X POST "http://127.0.0.1:$PORT/cx-store/v1/get?hash=$(echo "$H" | sed -n 's/.*hash="\([a-f0-9]*\)".*/\1/p')"
kill -TERM $DPID                                       # drains, exits cleanly
```

## Reading the wire: `inspect.cx` (cx-platform-store#7)

The store wire (the XSP store profile) has no Wireshark dissector, so a raw
capture is 17 + P-byte headers counted out by hand. `inspect.cx` reads one
capture per TCP direction — Wireshark's *Follow → TCP Stream → Save as → Raw*,
or `examples/cxstore/client-server`'s `make capture` — and answers ONE
transcript, correlated by stream-id:

```sh
cx --allow-read tooling/cxstore/inspect.cx client.c2s server.s2c | cx fmt
```

```
[xsp-transcript frames=37 exchanges=16
  [exchange stream='0' kind=handshake
    [frame dir=c2s v='1' type=request stream='0' flags=binary principal=anonymous frame-bytes='433' payload-bytes='416'
      [xsp-auth phase=hello … [nonce '0xbf1de60c…'] [endpoint tcp://127.0.0.1:18901]]]
    [frame dir=s2c … type=reply …  [xsp-auth phase=challenge …]] …]
  [exchange stream='102' kind=call
    [frame dir=c2s … type=request … [objects-put [o h='0x1220395c…(34 bytes)' …] …]]
    [frame dir=s2c … type=reply … [put-result stored=9]]] …]
```

Each frame names its direction, version, type, stream-id, flags (`binary`,
`eos`), principal (`anonymous` when the principal is empty), the frame's and the
payload's length, and the payload: a text envelope read back as the CX it
carries, a binary one as its value (the handshake's raw octets as hex). An
`exchange` is a request and its reply, a handshake, or an event stream with its
terminating `eos`/`error` frame (`kind=stream`). A `::bytes` field longer than
16 bytes shows its head and length; `--bytes` writes it whole. A malformed
capture is not guessed at — decode's own refusal is the answer (`CXER5000` an
unknown version, `CXER5005` a reserved flag bit, `CXER5003` an over-ceiling
length …, exit 1); a capture cut inside a frame ends in `[remainder dir= bytes=]`.

`conformance/captures/` holds a recorded client-server exchange and its
transcript; `make inspect` (part of `make check`) grades the tool on those real
bytes. A pcap file is not read: export the stream raw. A Wireshark Lua
dissector is not shipped — it would restate the frame in a second language.


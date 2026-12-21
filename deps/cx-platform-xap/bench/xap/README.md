# bench/xap — xap/fabric throughput harness (#608)

Measures the platform's hot paths against `vcx/target/cx`. **Gates
nothing** — numbers are environment-sensitive evidence for protocol and
compaction decisions, not assertions.

```
make build-vcx-dev
bench/xap/run.sh [K]      # K = scale knob, default 500
```

Emits one canonical `[bench-report stamp=… [bench-row …]…]` to stdout and
`vcx/target/bench-report.cx` — diffable across commits.

| scenario | rows | measures |
|---|---|---|
| `commit-latency` | unbound / journal-file / journal-ckpt | per-emit cascade latency, µs (min/avg/p50/p99/max, threshold-bucketed) |
| `boot-replay` | replay-full / replay-ckpt | fresh `[$xap:run]` re-fold time vs history (#595 checkpoints) |
| `render-cost` | — | page + /surface, cold vs warm (#594 cache) at K records |
| `ingest` | embedded / remote-journal | source-pump events/s, seed → fold, incl. the production topology (remote source + remote acts binding, #593/#607 batched appends) |

Identity used for the remote lanes is the RFC 8032/7748 TEST vectors the
conformance suite uses — bench-only, never deployment credentials. Seeding
runs as a separate process (the realistic producer topology; also #613).

## The xap-serving row (cx-private#2128)

`serve_row.sh` measures the storefront example's `things` page served over
real HTTP by `[$xap:serve]` (`serve_storefront.cx`, 100 records) against Go
`net/http` + `html/template` serving the same page (`serve_go/peer`). One
load generator (`serve_go/load`: keep-alive connections, each a closed loop
of GETs, warm-up then a measured window) drives every arm; the arms
alternate round by round. Each server lives a fixed time under
`/usr/bin/time -l` (its peak RSS). The first arm's page is the reference
and every other arm's page must be byte-equal to it, or the run stops
(rc 3). It reads requests a second, p99 latency and peak RSS per arm, the
middle of the rounds.

```
cd bench/xap/serve_go && go build -o /tmp/peer ./peer && go build -o /tmp/load ./load
cd .. && cx build --native --allow-env --allow-clock --allow-net=127.0.0.1:28950 \
  serve_storefront.cx -o /tmp/storefront -- train
LOAD=/tmp/load ./serve_row.sh cx=/tmp/storefront go=/tmp/peer
```

The `cx build --native` training run (`-- train`) serves the page and GETs
it `XS_TRAIN` times (default 2,000), so the hot path is the serving path.
An arm named `cx-run` runs a cx binary on the `.cx` file; an arm named
`go-cache` runs the Go peer with the page rendered once at start (the cx
arm answers from the projection cached at the runtime's commit).

<p align="center"><img src="cx-logo.png" width="96" alt="cx"></p>

# CX

[![Version](https://img.shields.io/badge/version-v0.18.0-blue.svg)](#status)
[![CX](https://img.shields.io/badge/CX-85.6%25_of_source-1a1a17.svg)](#status)
[![License](https://img.shields.io/badge/license-Apache--2.0-green.svg)](LICENSE)
[![Docs](https://img.shields.io/badge/docs-cxhome.org-brightgreen.svg)](https://cxhome.org/)

Reach for CX when the data is the point. One bracketed syntax is the document,
the query and the program. The file you read is the file you transform,
validate, hash, store and serve. No second language.

```cx
[service name=auth port=8443 tls=true
  [route path=/login  method=:post]
  [route path=/health method=:get]
  [active [?for [in $r //route] [yield $r@path]]]]
```

Same brackets, same parser. The `?` marks a subtree that runs. It is still
data: you can query it and transform it like any other node.

- A query is a pattern over the document.
- A fraction literal is an exact decimal. Mixing one with a binary float is
  refused.
- A program reads nothing it was not granted. The refusal is a value that
  names the flag.
- Regular expressions are RE2: no backtracking.
- State that outlives the program is two calls to a content-addressed store.
- An agent protocol message is an ordinary value projected to its wire form.

[cxhome.org](https://cxhome.org/) replays a conformance case for each line
every time the site is built.

## Speed

Every number is a row on [the report card](https://cxhome.org/report-card.html).

- **Native against CPython.** Build a program native: spectral-norm runs in
  0.84 s against 103.57 s, 123× faster, n-body 48.6× faster and a 100 MB CSV
  aggregate 7.7× faster, all three in less memory
  ([same program, same box, same run](https://cxhome.org/report-card.html#native-vs-python)).
- **Native against DuckDB and polars.** Level with the best of the two on all
  22 TPC-H queries, time and memory, and ahead on the 15 H2O queries
  ([the native rows](https://cxhome.org/report-card.html#language-native)).
- **Parallel.** One word, `[par]`: interpreted, on 28 workers, cx aggregates
  that CSV in 0.054 s against 3.54 s for Python's multiprocessing pool
  ([the interpreted rows](https://cxhome.org/report-card.html#language-interpreted)).

## Who it is for

CX is a general-purpose, agentic ready, programming language, highly capable in
business-critical systems: the ones that carry money, records and customers.

- **Every example is a test.** Each example in the docs is a conformance case,
  replayed against the `cx` that builds the site. A changed output stops the
  build.
- **Every speed claim can be run again.** A report card row names its box,
  its build and its command.
- **Native and interpreted agree.** `make check-backend-equality` requires
  byte-equal answers from ten whole programs, every way cx runs code.
- **Stable surface.** No breaking change to the C ABI, the binding APIs, the
  wire formats or the grammar without a documented migration
  ([`ROADMAP.md`](ROADMAP.md)).

## Install

```sh
curl -sSL https://cxhome.org/install | sh
```

The installer picks the latest release for your OS and architecture, checks
it against the release's `SHA256SUMS.txt`, and installs to `~/.local`
(`PREFIX=` changes that). Then:

```sh
cx demo
```

The default profile is `platform`. `CX_PROFILE=` installs a leaner one under
the same `cx` name:

```sh
curl -sSL https://cxhome.org/install | CX_PROFILE=data sh
```

| Profile | What it holds |
|---|---|
| `platform` (default) | everything: evaluator, standard library, store / fabric / XAP daemons |
| `cli` | evaluator, standard library, http client; no servers |
| `embed` | evaluator only, with the embed-shape `libcx` |
| `data` | parse / convert / canonical / hash / diff / validate; cannot run programs |

**Prebuilt tarballs.** Every
[release](https://github.com/cx-home/cx/releases/latest) carries the four
profiles for macOS on Apple silicon and Linux on arm64, with `libcx`, `cx.h`,
a conformance bundle, the VS Code extension and `SHA256SUMS.txt`. No build is
published for x86_64 or Windows.

```sh
tar -xzf cx-darwin-arm64.tar.gz
sudo install -m 755 cx /usr/local/bin/cx
cx --version
```

**From source.** You need make, a C compiler, a C++17 compiler (re2), SQLite's
library and git. The V toolchain is a submodule, so clone with `--recursive`
and without `--depth`:

```sh
git clone --recursive https://github.com/cx-home/cx
cd cx
make -C third_party/v   # one-time: build the vendored V toolchain
make deps-check         # verify the component sources under deps/ against deps.cxd
make build-vcx          # libcx + the cx CLI (staged at deps/cx-core-code/vcx/target/cx)
make promote-cli        # verify + install the CLI to /usr/local/bin
cx --version
```

The repository is the source snapshot of the release: the language core, the
data core, the platform libraries and the bindings are under `deps/`, each at
the commit `deps.cxd` pins, listed in `deps/SNAPSHOT.cxd`. The build fetches
nothing else and needs no installed `cx`.

**V users.** `v install --git https://github.com/cx-home/cx-v`

## Formats

CX converts to and from JSON, YAML, TOML, XML and CSV / TSV / PSV by
[spec](https://github.com/cx-home/cx/blob/main/deps/cx-core-data/spec/03-approved/core/conversions.md),
so you can adopt it one file at a time.

- **XML, JSON, YAML** — lossless with `--lossless`:
  `cx --to=json --lossless … | cx --from=json` gives the document back byte
  for byte.
- **TOML** — typed both ways. TOML has no place for type tags, so there is no
  lossless mode.
- **CSV / TSV / PSV** — typed per column. Delimited files carry no hierarchy,
  comments or type metadata.

| | JSON | YAML | TOML | XML | CX |
|---|:---:|:---:|:---:|:---:|:---:|
| Nested structures | ✓ | ✓ | ✓ | ✓ | ✓ |
| Typed scalars | partial | partial | ✓ | strings only | ✓ |
| Native tables | — | — | partial | — | ✓ |
| Comments | — | ✓ | ✓ | ✓ | ✓ |
| Schema language | external | external | external | XSD | built-in |
| Data and code in one syntax | — | — | — | — | ✓ |

The guide's [comparison](https://cxhome.org/comparison.html) goes format by
format, and sets CX beside Python.

## Documentation

**[cxhome.org](https://cxhome.org/)** has the guide, the quickstart, a
reference page for every bundled module, the playground and the LLM primer.
Offline: `make site`, then open `site/index.html`. `cx primer` prints the
primer for the binary you run.

## Platform

- **cx store** — a content-addressed multimodel store, in-process or served,
  on mem / file / sqlite / s3. Sixteen writers commit 10,000 records each in
  575.1 ms against 763.2 ms for PostgreSQL and 1,615.3 ms for MongoDB, and a
  SQL join over 1,000,000 orders answers in 2.6 ms against PostgreSQL's
  48.1 ms ([the platform rows](https://cxhome.org/report-card.html#platform)).
  [Guide](https://cxhome.org/store.html) ·
  [spec](https://github.com/cx-home/cx/blob/main/deps/cx-platform-store/spec/03-approved/platform/store.md)
- **store-serve** — the store as a daemon, with auth, observability and the
  XSP and gRPC transports.
  [Guide](https://cxhome.org/operations.html#ops-store-daemon)
- **cx fabric** — durable events. Three nodes publish 1,931 messages a
  second with every message flushed, against 129 for Kafka and 224 for NATS
  JetStream ([the platform rows](https://cxhome.org/report-card.html#platform)).
- **XAP** — features as sealed, signed CX artifacts served to clients.
  [Guide](https://cxhome.org/xap-distribution.html) ·
  [spec](https://github.com/cx-home/cx/blob/main/deps/cx-platform-xap/spec/03-approved/xap/xap.md)

[Operations](https://cxhome.org/operations.html) covers running it: the
process model, the store daemon, observability and deployment.

## Embedding libcx

`make install` installs `libcx`,
[`cx.h`](https://github.com/cx-home/cx/blob/main/deps/cx-core-code/include/cx.h) and
a pkg-config file, so `pkg-config --cflags --libs cx` works from any C
consumer. The versioned C ABI is
[`abi.md`](https://github.com/cx-home/cx/blob/main/deps/cx-core-data/spec/03-approved/core/abi.md).
The bindings for [Python](https://github.com/cx-home/cx/tree/main/deps/cx-binding-python),
[Go](https://github.com/cx-home/cx/tree/main/deps/cx-binding-go),
[Rust](https://github.com/cx-home/cx/tree/main/deps/cx-binding-rust) and
[V](https://github.com/cx-home/cx/tree/main/deps/cx-binding-v) are worked examples.

## Status

The current release is the version badge above. Each release's changes are in
[`CHANGELOG.md`](CHANGELOG.md) and the `RELEASE_NOTES_v*.md` files.
[`SECURITY.md`](SECURITY.md) has the security posture, and
[`ROADMAP.md`](ROADMAP.md) what comes next.

**The CX badge.** GitHub's language bar shows no CX because
[Linguist](https://github.com/github-linguist/linguist) has no entry for it.
The badge is measured by `scripts/lang_stats.cx` over tracked source and
refreshed with every release.

## Contributing

- **Report what breaks**: an issue with a minimal `.cx` repro.
- **Review**: corrections to the guide, anything that surprised you.
- **Suggest**: language and library ideas, missing conversions.

Pull requests are welcome. See [`CONTRIBUTING.md`](CONTRIBUTING.md) and
[`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md).

## License

Apache-2.0. See [`LICENSE`](LICENSE).

Everything in this repository, the components under `deps/` included, is licensed under Apache 2.0.

# CX — V

The V binding is `lang/v/native/`: it imports the V core directly. An earlier
C-ABI wrapper is archived under `lang/_archived/v-cffi/` and is not built.

## V users

Install the pure V package — no C dependency required:

```sh
v install --git https://github.com/cx-home/cx-v
```

See [cx-home/cx-v](https://github.com/cx-home/cx-v) for the full API and docs.

---

## The binding

### `lang/v/native/` — native binding (default)

Imports the V core (`vcx/cx/` + `vcx/code/`) directly. No FFI on hot paths.
This is the **default** import path for V users; the fastest variant on the
V VM. Compile with the Makefile's search path (`CX_V_SEARCH`: the `native`
directory's parent, then the pinned engine modules under `deps/`) and its
defines (`-gc e -d cx_db_sqlite -d cx_db_redis`), as `make lanes` does.

```v
import native as cx      // lang/v/native exposes the Layer-1 surface
doc := cx.parse(src)!
```

### `lang/_archived/v-cffi/` — C ABI wrapper (archived, not built)

The earlier wrapper over `libcx` (`import cffi`, the `C.cx_*` externs and a
17-member Table API) is archived: no `module cffi` is compiled from `lang/v/`,
so `import cffi` does not resolve. It was retired because its Table read
materialised the whole table on `iter_rows` (cx-private#1443); the C ABI
itself is graded in cx (`tests/abi/c_abi_test.c`, `cx corpus`), and this
repository's ABI-vectors lane (`make lanes`) drives the same vectors through
`native`. Use `native`.

## Requirements

- V 0.5 or later (`v --version` to check).
- The pinned engine sources under `deps/` (`make deps`); `native` imports the
  whole engine (`cx`, `code` and the platform modules), so the V search path is
  the Makefile's `CX_V_SEARCH`.

## Running the tests

```sh
make check
```

`check` verifies the pinned deps and runs the ABI-vectors lane through
`native`.

## Examples

`lang/v/examples/demo.v` reads, edits and streams a document, then selects and
modifies it with CXPath. `transform.v` converts the sample documents in
`lang/v/examples/data/` between CX, XML, JSON, YAML and TOML, and walks the
document API. Both import `native`, plus the engine's `cx` module for its node
types (`cx.Element`, `cx.mk_element`, `cx.sv_string`). `make examples` builds
both and runs them, and `make check` includes it:

```sh
make examples
```

## 30-second quickstart

<!-- quickstart-begin: v -->
```v
import native as cx

fn main() {
    // Parse + read a value out
    doc := cx.parse('[server port=8080 host=localhost]') or { panic(err) }
    server := doc.at('server') or { panic('no server') }
    println(server.attr('port'))   // 8080

    // Round-trip to JSON, lossless (an i64 past 2^53 stays exact)
    out := cx.to_json('[user id=9007199254740993]') or { panic(err) }
    println(out)

    // The data model: CX text to V's json2.Any and back
    data := cx.loads('[config [debug false] [ttl 300]]') or { panic(err) }
    println(data)                                // {"config":{"debug":false,"ttl":300}}
    println(cx.dumps(data) or { panic(err) })    // [config debug=false ttl=300]
}
```
<!-- quickstart-end -->

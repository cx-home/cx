# Editor-surface parity register

`make check-editor-surface-parity` re-derives every column below from the
surface itself and fails on ANY disagreement with this file, in BOTH
directions. A registry directive whose cell says `yes` but which the surface
lacks is red; a directive the surface covers whose cell says `defer:` is ALSO
red, so paying the debt down is forced to update this register. The register
can only shrink.

Same shape as `check-inmodule-test-roster` (#1209) and
`check-build-input-roster` (#1065): derive at gate time, compare to a
checked-in roster, and refuse to vouch when a derivation produces nothing.

The single source of truth for the row set is `vcx/cx/program_tokens.v`'s
`directive_names` (80 names at the time of writing). A directive added there
with no row here is red — that is the arm that stops a NEW directive from
joining the debt silently.

## Columns, and what each is derived from

| column | derived from | exhaustive? |
|---|---|---|
| `hover` | keys of `directive_docs`, `vcx/cmd/lsp_content.v` | yes — `hover_docs_for` consults exactly that map |
| `help` | keys of `directive_help()`, same file | yes — the curated completion prose; everything else takes a generic fallback |
| `snippet` | keys of `completion_snippet_for`'s map, same file | yes |
| `tmlang` | the `keyword.control.*.cx` match alternation, `tooling/vscode/syntaxes/cx.tmLanguage.json` | yes |
| `vscode` | `prefix` values in `tooling/vscode/snippets/cx.json`, longest-registry-prefix match | presence only |

## Two surfaces DELIBERATELY have no column

**tree-sitter.** `queries/highlights.scm` colours
`(unknown_directive (directive_head) @keyword.directive)` and `grammar.js`
carries no directive name list at all — `unknown_directive` is a deliberate
catch-all. A presence column would read 80/80 forever, **including for
directives that do not exist**. That is the "green but proves nothing" failure
mode this repo has already paid for twice (`verify-playground-examples`,
`test-binding-api-parity` #1180). The only honest check is behavioural — parse
`[?NAME …]`, assert no ERROR node and a `@keyword.directive` capture — and it
needs the `tree-sitter` CLI, which is not invoked anywhere in the Makefile
today. That is a separate decision, not a column.

**Neovim vim-syntax.** `tooling/neovim/syntax/cx.vim:62` matches a generic
region `\[?\%([a-z][a-z0-9-]*\|=\)`, so presence parity is vacuous for the same
reason. The gate instead asserts, non-vacuously and narrowly, that every
registry name matches that head character class — so a future directive with a
digit-initial or uppercase segment cannot silently stop highlighting.

## Behaviour, not just presence

This register answers "does the surface have an entry". That a hover string is
non-empty and names its own directive, and that a snippet body parses, are
pinned separately in `vcx/tests/lint_lsp_umbrella_test.v` beside
`test_lsp_directive_surface_equals_the_registry`.

## Non-registry keys, allowed by name

`cx` is the real `[?cx …]` self-host head and is not in `directive_names`; it
is exempt in the `hover`, `help` and `snippet` columns. `include` is NOT
exempt: the completion set is registry-derived, so an `include` snippet is
unreachable dead surface and the gate says so.

## The register

| directive | hover | help | snippet | tmlang | vscode |
|---|---|---|---|---|---|
| `match` | yes | yes | yes | yes | yes |
| `for` | yes | yes | yes | yes | yes |
| `for-array` | defer: #1171 | defer: #1171 | defer: #1171 | yes | yes |
| `for-map` | defer: #1171 | defer: #1171 | defer: #1171 | yes | yes |
| `let` | yes | yes | yes | yes | yes |
| `fn` | yes | yes | yes | yes | yes |
| `def` | yes | yes | yes | yes | yes |
| `if` | yes | yes | yes | yes | yes |
| `else` | defer: #1171 | defer: #1171 | defer: #1171 | yes | yes |
| `pipe` | defer: #1171 | yes | defer: #1171 | yes | yes |
| `modify` | defer: #1171 | yes | defer: #1171 | yes | yes |
| `map` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `reduce` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `with-open` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `with-scope` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `lib` | defer: #1171 | yes | defer: #1171 | yes | yes |
| `const` | defer: #1171 | yes | defer: #1171 | yes | yes |
| `filter` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `take` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `drop` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `take-while` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `drop-while` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `zip` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `enumerate` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `chunks` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `concat` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `cycle` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `scan` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `flatten` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `partition` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `group-by` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `to-sequence` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `to-array` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `to-map` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `view` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `views` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `retry` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `timeout` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `circuit-breaker` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `fallback` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `rate-limit` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `bulkhead` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `http-service` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `service-handle` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `http-client` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `worker` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `worker-handle` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `channel` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `send` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `receive` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `try-send` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `try-receive` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `close` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `select` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `subscribe` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `monitor` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `stop` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `wait-for` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `async` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `await` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `await-all` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `await-any` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `await-race` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `cancel` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `check-cancel` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `sleep` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `with-error-hook` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `with-caps` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `secret` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `reveal` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `str` | defer: #1171 | defer: #1171 | defer: #1171 | yes | yes |
| `element` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `attr` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `entry` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `name` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `quote` | defer: #1171 | yes | defer: #1171 | yes | defer: #1171 |
| `unquote` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `splice` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `eval` | yes | yes | yes | yes | defer: #1171 |
| `meta` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `do` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |
| `loop` | defer: #1171 | defer: #1171 | defer: #1171 | yes | defer: #1171 |

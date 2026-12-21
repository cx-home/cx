// scripts/wasm/run_parity.mjs — WASM × native parity smoke test.
//
// Iterates every code fixture in conformance/code.txt, runs each
// (in_cx, in_code) pair through libcx.wasm's cx_code_eval (post-rename),
// and compares the output byte-by-byte against
// `out_text`. v0.8.0 fixture surface: section header is
// `--- in_code` (post-Phase-12.2 rename from `--- in_cxl`); the
// primary fixture file is conformance/code.txt (renamed from
// conformance/eval.txt / conformance/programs.txt).
//
// Usage:
//   node scripts/wasm/run_parity.mjs
//   node scripts/wasm/run_parity.mjs --verbose   # show every diff
//   node scripts/wasm/run_parity.mjs --file PATH.cxd [--ids a,b,c]
//     another corpus file (a platform one, e.g. cx-platform-flow's flow.cxd),
//     optionally only the named case ids
//
// Every case runs under sched's :manual clock, selected ONCE at construction
// through cxlib.wasmSetManualClock — exactly where the native fixture harness
// sets the mode (sched.md §3.3, RULED: 1387-a).
//
// Exit code: 0 if pass-count == expected-count, 1 otherwise.

import { createRequire } from 'node:module'
import { execFileSync } from 'node:child_process'
import { resolve } from 'node:path'

const require = createRequire(import.meta.url)
const ROOT = resolve(import.meta.dirname, '..', '..')
const VERBOSE = process.argv.includes('--verbose')
const argAfter = (flag) => {
  const i = process.argv.indexOf(flag)
  return i >= 0 && i + 1 < process.argv.length ? process.argv[i + 1] : undefined
}
const FILE = resolve(argAfter('--file') || resolve(ROOT, 'conformance/code.cxd'))
const IDS = argAfter('--ids') ? new Set(argAfter('--ids').split(',')) : null

// ── load cxlib ─────────────────────────────────────────────────────────────
globalThis.createCxModule = require(resolve(ROOT, 'dist/wasm/libcx.js'))
require(resolve(ROOT, 'dist/wasm/cxlib.js'))
const cxlib = globalThis.cxlib
if (!cxlib) {
  console.error('cxlib not loaded — did `make build-wasm` run?')
  process.exit(2)
}
await cxlib.ready
if (!cxlib.wasmSetManualClock(true)) {
  console.error('cxlib.wasmSetManualClock(true) was refused — the selector must run before the first evaluation')
  process.exit(2)
}

// ── parse fixtures ─────────────────────────────────────────────────────────
// Load conformance/code.cxd via the CX-native loader. The canonical fixture
// format is the CX document (.cxd); rather than hand-roll a CX parser in JS,
// delegate to the native cx binary through a thin JSON emitter
// (scripts/_fixtures_to_json.cx), keeping the .cxd the single source of
// truth. Returns [{id, tags, <section-key>: body, ...}]. CX_BIN overrides
// the binary (default: the repo build at vcx/target/cx).
function loadFixtures() {
  const cxBin = process.env.CX_BIN || resolve(ROOT, 'vcx/target/cx')
  // scripts/_fixtures_to_json.cx is repo=cx (RULED: D68a, K7a crossing 2a) —
  // it never travels with this repository, pinned or standalone — so the
  // front door that builds this pin sets CX_FIXTURES_TO_JSON to its own copy.
  const fixturesToJson = process.env.CX_FIXTURES_TO_JSON || resolve(ROOT, 'scripts/_fixtures_to_json.cx')
  const out = execFileSync(
    cxBin,
    ['--allow-read', '--allow-write',
     fixturesToJson, FILE],
    { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 },
  )
  return JSON.parse(out)
}

const fixtures = loadFixtures()

// ── filter ──────────────────────────────────────────────────────────────────
// Only fixtures with both in_cx and in_code plus an out_text expectation.
// Skip regex-tagged and error-path (out_err) fixtures.
const runnable = fixtures.filter(f =>
  f.in_cx !== undefined &&
  f.in_code !== undefined &&
  f.out_text !== undefined &&
  !f.tags.includes('regex') &&
  (IDS === null || IDS.has(f.id))
)
const skipped = fixtures.length - runnable.length

// ── run ────────────────────────────────────────────────────────────────────
let pass = 0, fail = 0
const fails = []
for (const f of runnable) {
  let got
  try {
    got = cxlib.evalCode(f.in_code, 'text', f.in_cx)
  } catch (e) {
    got = '<<threw>>: ' + (e.message || String(e))
  }
  // Normalize trailing whitespace — the fixture file conventionally
  // strips trailing newlines; cxlib's emitter sometimes keeps them.
  const norm = (s) => s.replace(/\s+$/, '')
  if (norm(got) === norm(f.out_text)) {
    pass++
    if (VERBOSE) console.log(`  PASS ${f.id}`)
  } else {
    fail++
    fails.push({ id: f.id, expected: f.out_text, got })
    if (VERBOSE) {
      console.log(`  FAIL ${f.id}`)
      console.log(`    expected: ${JSON.stringify(f.out_text)}`)
      console.log(`    got     : ${JSON.stringify(got)}`)
    }
  }
}

// ── report ─────────────────────────────────────────────────────────────────
console.log(`scanned : ${fixtures.length} fixtures`)
console.log(`runnable: ${runnable.length} (skipped ${skipped} — regex / no out_text)`)
console.log(`pass    : ${pass}`)
console.log(`fail    : ${fail}`)
if (fail > 0 && !VERBOSE) {
  console.log()
  console.log('Failing fixture IDs (re-run with --verbose for diffs):')
  for (const f of fails) console.log(`  ${f.id}`)
}

process.exit(fail === 0 ? 0 : 1)

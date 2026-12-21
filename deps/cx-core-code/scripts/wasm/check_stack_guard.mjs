// check_stack_guard.mjs — #353 wasm stack-guard verification (+ calibration).
//
// The wasm build's #319 guard is a linear-memory CONSUMPTION cap
// (CX_WASM_HOST_BUDGET in cx_stack_guard.c): host-JS call frames exhaust V8's
// ~1 MB stack at depth ~94-100 (measured, node v22, default stack), so the
// guard must raise catchable CXER0272 at roughly HALF that depth — measured
// through the trip-depth bisect below, since linear-bytes-per-level is fixed
// for the single wasm build mode.
//
// Usage:  node scripts/wasm/check_stack_guard.mjs            # verify (exit 1 on fail)
//         node scripts/wasm/check_stack_guard.mjs --calibrate # print trip depth only
//
// LIBCX_JS (env) selects the emscripten artifact to probe (path relative to
// the repo root; default dist/wasm/libcx.js — the plain ASYNCIFY=0 build).
// e.g. LIBCX_JS=dist/wasm/libcx-async.js probes the playground bundle.
//
// JSPI gating: the playground bundles are built with ASYNCIFY_MODE=2 (JSPI,
// -sASYNCIFY=2, #930). Node v22 does NOT implement the JSPI API — even with
// --experimental-wasm-jspi, WebAssembly.Suspending stays undefined (measured
// 2026-08-23, node v22.22.2) — so a JSPI artifact aborts at instantiation
// ("JSPI not supported by current environment"). When that abort is detected
// this script SKIPS (exit 0 with a loud note) instead of reporting a bogus
// guard failure: verify the JSPI artifact's guard in a browser instead
// (scripts/gen_guide/playground/jspi_probe.html, served via guide_serve.cx).
//
// Node API wrinkle: cxlib.js's loader injection needs `document`; under node,
// predefine globalThis.createCxModule from libcx.js BEFORE requiring cxlib.js.
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { dirname, resolve } from "node:path";

const repo = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const artifact = process.env.LIBCX_JS || "dist/wasm/libcx.js";
const calibrateOnly = process.argv.includes("--calibrate");

// Each probe runs in a fresh subprocess: a host RangeError wedges the module.
function probe(depth) {
  const prog =
    "[?def f ($n) [?if [= $n 0] [then 0] [else [+ 1 [$f [- $n 1]]]]]] [$f " + depth + "]";
  return probeProg(prog);
}

function probeProg(prog) {
  const src =
    'globalThis.createCxModule = require("' + repo + '/' + artifact + '");\n' +
    'const cxlib = require("' + repo + '/dist/wasm/cxlib.js");\n' +
    "(async () => {\n" +
    "  await cxlib.ready;\n" +
    '  try { console.log("OK:" + cxlib.evalCode(' + JSON.stringify(prog) + ', "text", "").trim()); }\n' +
    '  catch (e) { console.log("ERR:" + String(e).slice(0, 160)); }\n' +
    '})().catch(e => console.log("FAIL:" + String(e).slice(0, 160)));\n';
  try {
    return execFileSync("node", ["-e", src], { timeout: 90000 }).toString().trim().split("\n").pop();
  } catch (e) {
    return "PROC-DIED:" + String(e.stdout || e).slice(0, 160);
  }
}

function classify(r) {
  // The guard err is a VALUE (§9.1 errors-as-values): eval succeeds and the
  // rendered result IS the [err code=cx-err:CXER0272 …] element — so check
  // the err code BEFORE the OK prefix.
  if (r.includes("CXER0272")) return "guard";
  if (r.startsWith("OK:")) return "ok";
  return "host-death"; // RangeError / abort / wedge — the #353 failure mode
}

// 0. JSPI artifact under a non-JSPI node: skip loudly (see header).
const smoke = probe(1);
if (smoke.includes("JSPI not supported")) {
  console.log("SKIP: " + artifact + " is a JSPI build (-sASYNCIFY=2) and this node lacks");
  console.log("      WebAssembly.Suspending — the module cannot instantiate here.");
  console.log("      Verify its stack guard in a JSPI-capable browser (Chromium 137+):");
  console.log("      make guide-http, then open /playground/jspi_probe.html.");
  process.exit(0);
}

// 1. Bisect the guard trip depth.
let lastOk = 0, firstTrip = 0;
for (const d of [10, 20, 30, 40, 60, 80, 120, 200]) {
  const c = classify(probe(d));
  if (c === "ok") lastOk = d;
  else { firstTrip = d; break; }
}
if (firstTrip === 0) {
  console.error("FAIL: no guard trip up to depth 200 — host RangeError window unguarded");
  process.exit(1);
}
let lo = lastOk, hi = firstTrip;
while (hi - lo > 2) {
  const mid = (lo + hi) >> 1;
  if (classify(probe(mid)) === "ok") lo = mid; else hi = mid;
}
console.log("guard trip depth ≈", hi, "(last clean:", lo + ")");
if (calibrateOnly) process.exit(0);

// 2. The trip must be the CATCHABLE guard err, not a host death, and must
//    fire with margin below the measured host RangeError depth (~94).
const atTrip = probe(hi);
if (classify(atTrip) !== "guard") {
  console.error("FAIL: first failure at depth", hi, "is not CXER0272:", atTrip);
  process.exit(1);
}
if (hi > 80) {
  console.error("FAIL: guard trips at", hi, "— too close to the ~94-100 host RangeError window");
  process.exit(1);
}
if (hi < 20) {
  console.error("FAIL: guard trips at", hi, "— budget too conservative, usable depth crippled");
  process.exit(1);
}

// 3. Deep lane well past the host window: still the guard err, never RangeError.
const deep = probe(500);
if (classify(deep) !== "guard") {
  console.error("FAIL: depth-500 lane not guarded:", deep);
  process.exit(1);
}

// 4. Recoverability: [?fallback] catches the guard err.
const rec = probeProg(
  "[?def f ($n) [?if [= $n 0] [then 0] [else [+ 1 [$f [- $n 1]]]]]] " +
  "[?fallback [$f 500] [recover-with 'saved']]"
);
if (!rec.startsWith("OK:") || !rec.includes("saved")) {
  console.error("FAIL: guard err not recoverable via [?fallback]:", rec);
  process.exit(1);
}

// 5. Tail loop unaffected (trampolined — no depth consumption). The calls are
//    `$`-headed: a bare `[loop …]` is a data element, not a call (code.md
//    §12.2.3), and answered itself.
const tail = probeProg(
  "[?def loop ($n $acc) [?if [> $n 0] [then [$loop [- $n 1] [+ $acc 1]]] [else $acc]]] [$loop 20000 0]"
);
if (tail !== "OK:20000") {
  console.error("FAIL: tail loop lane:", tail);
  process.exit(1);
}

// 6. The playground's diagram emitter (a CX module, code_diagram_view_cx)
//    over a program it walks about 20 calls deep answers its diagram at every
//    level: the guard's budget is a depth proxy, so a frame the evaluator's
//    recursion passes through (eval_call: every level of a non-tail
//    recursion) growing by 1 KB at -O0 refused this program at call depth 20
//    (cx-examples#249's fused join; the playground's 241-json-in-and-out).
function probeDiagram(prog, level) {
  const src =
    'globalThis.createCxModule = require("' + repo + '/' + artifact + '");\n' +
    'const cxlib = require("' + repo + '/dist/wasm/cxlib.js");\n' +
    "(async () => {\n" +
    "  await cxlib.ready;\n" +
    '  try { console.log("OK:" + String(cxlib.diagram(' + JSON.stringify(prog) + ', "mermaid:' + level + '") || "").split("\\n")[0]); }\n' +
    '  catch (e) { console.log("ERR:" + String(e.message || e).slice(0, 160)); }\n' +
    '})().catch(e => console.log("FAIL:" + String(e).slice(0, 160)));\n';
  try {
    return execFileSync("node", ["-e", src], { timeout: 90000 }).toString().trim().split("\n").pop();
  } catch (e) {
    return "PROC-DIED:" + String(e.stdout || e).slice(0, 160);
  }
}
const jsonProg =
  "[?lib 'cx-stdlib/json' as=json]\n[?let [= $doc [$json:parse '{\"order\": {\"id\": 7, \"items\": [\"pen\", \"ink\"], \"paid\": true}}']]\n" +
  "  [round-trip [as-cx $doc] [items [?splice $doc.order.items]] [back [$json:emit {order: {id: 7, items: [\"pen\", \"ink\"], paid: true}}]]]]";
for (const level of ["min", "compact", "full"]) {
  const d = probeDiagram(jsonProg, level);
  if (!d.startsWith("OK:") || d === "OK:") {
    console.error("FAIL: diagram emitter at level", level, "over a program it walks ~20 calls deep:", d);
    process.exit(1);
  }
}

console.log("PASS: wasm stack guard — trip", hi, "| deep=CXER0272 | fallback-recovers | tail clean | diagram emitter answers");

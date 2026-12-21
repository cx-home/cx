// check_diagram_depth.mjs — the diagram emitter's recursion window in the
// wasm build (cx-private#1934).
//
// The playground's diagram emitter ([$cxdg:code-diagram], reached through
// vcx/code/diagram_cx_seam.v) is cx code run on the compiled path: every
// level of its walk over the program is a cycle through exec_node. The wasm
// build compiles the evaluator at -O0 — every local of every arm of
// exec_node takes stack — against the fixed linear-stack budget of
// cx_stack_guard.c (CX_WASM_HOST_BUDGET), so a local added to any arm of
// exec_node shrinks the window of every recursion at once. A nested [?let]
// three deep (the primer's program-ophole-006-op-table-end-to-end and
// ap-nested-let-wrong) reached call depth 16 and refused with CXER0272
// when the [?let] arm grew the frame (lever 8b of cx-private#1934, the
// held answer's release at the binding's exit); exec_let, its own frame,
// put the window back (code.md §7.7).
//
// This check drives the same cxlib.diagram call the playground gate makes
// (cx-private scripts/test_playground_mermaid.mjs) over those two shapes at
// every detail level of the auto view and refuses on a stack-exhausted
// answer; --calibrate also prints the deepest [?let] nesting the emitter
// draws at the compact level (each probe in its own process: a host
// RangeError wedges the module).
//
// Usage:  node scripts/wasm/check_diagram_depth.mjs              # verify (exit 1 on fail)
//         node scripts/wasm/check_diagram_depth.mjs --calibrate  # + the deepest nesting drawn
//
// WASM_DIR (env) names the directory holding the node-loadable bundle
// (libcx-sync.js, else libcx.js) and cxlib.js — default dist/wasm of this
// repo; the playground gate's is <cx-private>/dist/wasm. The JSPI bundles
// (libcx-async / libcx-pthreads) do not instantiate under node.
import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, resolve } from "node:path";

const repo = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const wasmDir = resolve(process.env.WASM_DIR || resolve(repo, "dist/wasm"));
const calibrate = process.argv.includes("--calibrate");
const bundle = ["libcx-sync.js", "libcx.js"].map(f => resolve(wasmDir, f)).find(existsSync);
if (!bundle || !existsSync(resolve(wasmDir, "cxlib.js"))) {
  console.error(`SETUP: no node-loadable bundle (libcx-sync.js or libcx.js) with cxlib.js under ${wasmDir}`);
  process.exit(2);
}

// The two primer shapes the gate refused at call depth 16, verbatim.
const SHAPES = {
  "program-ophole-006-op-table-end-to-end":
    "[?lib 'cx-stdlib/map']\n[?let [= $ops {'+': [+ _ _], '-': [- _ _], '*': [* _ _]}]\n  [?let [= $k '*']\n    [?let [= $f [$map:get $ops $k]] [$f 6 7]]]]",
  "ap-nested-let-wrong":
    "[?let [= $a 1]\n  [?let [= $b [+ $a 1]]\n    [?let [= $c [+ $b 1]]\n      [row a=$a b=$b c=$c]]]]",
};
const LEVELS = ["min", "compact", "full"];
// the gate's views (auto first, the forced views after it); a forced view the
// emitter does not draw for a shape answers CXER0282 — a skip there, as in the gate
const VIEWS = ["auto", "erd", "cfg", "seq", "effects", "instance"];

// nested(n): a [?let] chain n deep, each binding one more than the last
function nested(n) {
  let body = "[row " + Array.from({ length: n }, (_, i) => `a${i + 1}=$a${i + 1}`).join(" ") + "]";
  for (let i = n; i >= 1; i--) {
    const v = i === 1 ? "1" : `[+ $a${i - 1} 1]`;
    body = `[?let [= $a${i} ${v}]\n${body}]`;
  }
  return body;
}

// probe(src, levels, view): one process; a line per level — OK:<lines>, SKIP:<code>, ERR:<message>
function probe(src, levels, view) {
  const js =
    `globalThis.createCxModule = require(${JSON.stringify(bundle)});\n` +
    `require(${JSON.stringify(resolve(wasmDir, "cxlib.js"))});\n` +
    "(async () => {\n" +
    "  await cxlib.ready;\n" +
    `  for (const level of ${JSON.stringify(levels)}) {\n` +
    `    try { const d = cxlib.diagram(${JSON.stringify(src)}, "mermaid:" + level, ${JSON.stringify(view)}) || ""; console.log("OK:" + level + ":" + d.split("\\n").length); }\n` +
    '    catch (e) { const m = String(e && e.message || e); console.log((/CXER0282/.test(m) ? "SKIP:" : "ERR:") + level + ":" + m.slice(0, 200)); }\n' +
    "  }\n" +
    '})().catch(e => console.log("FAIL:" + String(e).slice(0, 200)));\n';
  try {
    return execFileSync("node", ["-e", js], { timeout: 120000 }).toString().trim().split("\n");
  } catch (e) {
    return ["PROC-DIED:" + String(e.stdout || e).slice(0, 200)];
  }
}

let fail = 0;
for (const [id, src] of Object.entries(SHAPES)) {
  for (const view of VIEWS) {
    for (const line of probe(src, LEVELS, view)) {
      const ok = line.startsWith("OK:") || line.startsWith("SKIP:");
      if (!ok) fail++;
      console.log(`${ok ? "ok  " : "FAIL"} ${id} · ${view} · ${line}`);
    }
  }
}
if (calibrate) {
  const deepest = [];
  for (const view of VIEWS) {
    let d = 0, why = "";
    for (let n = 1; n <= 12; n++) {
      const [line] = probe(nested(n), ["compact"], view);
      if (line.startsWith("SKIP:")) { why = "not drawn"; break; }
      if (!line.startsWith("OK:")) { why = line.slice(0, 90); break; }
      d = n;
    }
    deepest.push(`${view} ${d}${why ? " (" + why + ")" : ""}`);
  }
  console.log(`calibrate: deepest [?let] nesting drawn at compact — ${deepest.join("; ")}`);
}
if (fail) {
  console.error(`FAIL: ${fail} diagram(s) refused — the wasm build's evaluator frame grew past the window (code.md §7.7)`);
  process.exit(1);
}
console.log("OK — the gate's nested-[?let] shapes draw at every level in the wasm build");

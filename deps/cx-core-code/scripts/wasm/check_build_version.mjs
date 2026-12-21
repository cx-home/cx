// check_build_version.mjs — the wasm engine names the build the native cx names
// (cx-private#2053).
//
// The playground's status line prints cxlib.version(). The C ABI's cx_version()
// is the semver identity alone (X.Y.Z-dev, #984: libcx stays a function of
// source + VERSION + tag state), so a page built from any head read the same and
// nobody could tell which head built it. The front door now hands the wasm build
// its own `cx version` headline (CX_BUILD_VERSION, e.g. v0.18.0-pre.1-dev+<sha>,
// the bare tag on a release build); the build stamps it into the wasm-only export
// cx_wasm_build_version, and cxlib.version() answers it.
//
// This check loads the node-loadable bundle (libcx-sync.js, else libcx.js) with
// its cxlib.js and refuses unless cxlib.version() is exactly the expected string.
//
// Usage:  CX_BUILD_VERSION='v…' node scripts/wasm/check_build_version.mjs
//         node scripts/wasm/check_build_version.mjs 'v…'
// WASM_DIR (env) names the bundle directory — default dist/wasm of this repo.
// Exit: 0 match, 1 mismatch, 2 setup (no bundle / no expected string).
import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, resolve } from "node:path";

const repo = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const wasmDir = resolve(process.env.WASM_DIR || resolve(repo, "dist/wasm"));
const want = (process.argv[2] || process.env.CX_BUILD_VERSION || "").trim();
if (!want) {
  console.error("SETUP: no expected build version (argument or CX_BUILD_VERSION)");
  process.exit(2);
}
const bundle = ["libcx-sync.js", "libcx.js"].map(f => resolve(wasmDir, f)).find(existsSync);
if (!bundle || !existsSync(resolve(wasmDir, "cxlib.js"))) {
  console.error(`SETUP: no node-loadable bundle (libcx-sync.js or libcx.js) with cxlib.js under ${wasmDir}`);
  process.exit(2);
}
const js =
  `globalThis.createCxModule = require(${JSON.stringify(bundle)});\n` +
  `require(${JSON.stringify(resolve(wasmDir, "cxlib.js"))});\n` +
  "cxlib.ready.then(() => { process.stdout.write('VERSION:' + cxlib.version()); process.exit(0); })\n" +
  "  .catch(e => { process.stdout.write('FAIL:' + String(e).slice(0, 200)); process.exit(3); });\n";
let out;
try {
  out = execFileSync("node", ["-e", js], { timeout: 120000 }).toString().trim();
} catch (e) {
  out = "PROC-DIED:" + String(e.stdout || e).slice(0, 200);
}
const got = out.startsWith("VERSION:") ? out.slice("VERSION:".length) : null;
if (got === want) {
  console.log(`[build-version] OK — cxlib.version() = '${got}' (${bundle})`);
  process.exit(0);
}
console.error(`[build-version] MISMATCH — cxlib.version() = ${got === null ? out : `'${got}'`}, the native cx says '${want}' (${bundle})`);
process.exit(1);

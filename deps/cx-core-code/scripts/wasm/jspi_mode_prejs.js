// jspi_mode_prejs.js — stamped into the emscripten factory via --pre-js
// when the build runs with ASYNCIFY=1 ASYNCIFY_MODE=2 (JSPI, -sASYNCIFY=2).
//
// cxlib.js reads Module.cxAsyncifyMode to pick the async call path:
//   2         → JSPI: wrap raw wasm exports with WebAssembly.promising
//               (ccall {async:true} is classic-Asyncify plumbing and
//               throws `TypeError: ret.then is not a function` under
//               JSPI — measured, emcc 5.0.7).
//   undefined → classic Asyncify (or plain build): keep the historic
//               ccall {async:true} path. Old artifacts never define
//               this flag, so they keep working unchanged.
//
// This must be a build-time stamp, not a runtime probe: a classic
// -sASYNCIFY=1 artifact running in a JSPI-capable browser would pass
// any `WebAssembly.Suspending` feature test, and wrapping a
// classic-instrumented export with WebAssembly.promising silently
// bypasses the Asyncify unwind machinery.
Module['cxAsyncifyMode'] = 2;

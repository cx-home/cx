# `cx-stdlib/ffi` — calling a C function in process

```cx
[module-meta name=ffi ring=1 tier=B status=current]
```

**Status:** Current — the owner's ruling of 2026-10-23 on cx-core-code#185, option (b): an
in-process FFI over a closed signature set, behind a new deny-by-default capability, in the
cli and platform builds only.

## §1. Scope

A program loads a shared library and calls a C function in it, in the same process, over a
CLOSED set of C kinds (§3). It is the in-process counterpart of `cx-stdlib/process` (which
runs a separate executable) and of embedding (libcx called from a C, Go, Python or Rust host).
Programming-Idioms 190 — `void foo(double *a, int n)` called with an array of ten doubles —
is in the set: `(:void, :f64-array)`.

## §2. Surface

```
[?def open  scope=public impure [returns element] ($path::string) ...]
[?def fn    scope=public impure [returns element] ($lib::element $name::string $sig::any) ...]
[?def call  scope=public impure [returns any]     ($fn::element *$args) ...]
[?def close scope=public impure [returns null]    ($lib::element) ...]
```

- `open(path)` — `dlopen(path, RTLD_NOW | RTLD_LOCAL)`; answers the handle
  `[ffi-lib id=N path=P]`. A path that does not load refuses `CXER7800 E_FFI_LOAD` with the
  loader's own message (`dlerror`).
- `fn(lib, name, sig)` — `dlsym` the symbol and bind it to a signature: a sequence of kind
  atoms, the return kind first — `[$ffi:fn $lib "foo" (:void, :f64-array)]`. Answers
  `[ffi-fn id=M name=NAME sig=':void :f64-array']`. A missing symbol refuses
  `CXER7801 E_FFI_SYMBOL`; a signature outside §3 refuses `CXER7802 E_FFI_SIGNATURE` naming
  the kind or the count; a closed library refuses `CXER7803 E_FFI_CLOSED`.
- `call(fn, args…)` — converts each argument to its parameter's C kind (§3), calls, and
  answers the return converted back (`null` for `:void`). When the signature takes an array,
  the answer is the sequence `(RETURN, ARRAY…)` — each array as the C function left its
  buffer, in parameter order. A wrong arity or an argument of another kind refuses
  `CXER0100` naming the argument; a function of a closed library refuses `CXER7803`.
- `close(lib)` — `dlclose`; idempotent. Functions bound from it refuse `CXER7803`
  afterwards.

## §3. The signature set (closed)

| kind | C type | cx value in | cx value out |
|---|---|---|---|
| `:void` | `void` (return only) | — | `null` |
| `:i64` | `int64_t` (an `int` parameter reads the low half the ABI hands it) | `int` | `int` |
| `:f64` | `double` | `float` (an `int` reads as its float) | `float` |
| `:string` | `const char *`, NUL-terminated UTF-8, valid for the call (parameter only; a NUL inside refuses `CXER0100`) | `string` | — |
| `:f64-array` | `double *` followed by its length as an integer parameter — ONE cx argument, TWO C parameters | array or sequence of numbers | the buffer after the call, an array of floats |
| `:i64-array` | `int64_t *` followed by its length | array or sequence of ints | the buffer after the call, an array of ints |

A signature has at most six cx parameters, and at most eight integer-class C parameters (an
`:i64`, a `:string`, each array's pointer and length) and eight `double` ones; anything past
refuses `CXER7802`. The buffers an array or a string is passed in are the call's own copies:
C never receives a pointer into a cx value, and nothing it keeps outlives the call.

**The call shape.** On the two ABIs the cli and platform builds target — System V x86-64 and
AAPCS64 (Apple's arm64 too) — integer-class and floating-point arguments travel in two
separate register banks, each in its own order, and a non-variadic callee reads only the
registers its parameters name. So one call shape serves the whole set: eight integer and
eight double registers filled in the signature's order within each class, nothing on the
stack, the return read from the integer or the float return register (cx_ffi.c). No libffi
and no runtime code generation. A variadic C function (`printf`) is outside the set: it is
not guaranteed to be called correctly.

## §4. Capability

`open`, `fn` and `call` are effect points charged the **`ffi`** capability (security.md §2,
§2.1): loading native code and running it in process. Native code runs with the process's
whole authority, outside every other capability, so the grant is the whole authority of the
process: `ffi` is deny-by-default, is NOT carried by `--allow-common` or `--probe`, and is
granted only by `--allow-ffi` (or `--allow-all`). The grant takes no resource scope (as for
every capability but `read`, `write` and `net`, cli.md). `close` takes no capability — it
releases a handle already granted, as `io:close` does. Without the grant each charged verb
refuses `CXER0271` naming `ffi`, before any argument is read. A `pure` `[?def]` calling any verb is `CXER0233`, and a
compiled or native run never makes the call (cx-core-code#176).

## §5. Profiles

The `ffi` pack is one of the local-effect packs the embed profile compiles out
(`-d cx_no_pack_ffi`): in an embed build `[?lib 'cx-stdlib/ffi']` refuses `CXER0213`
naming the pack, and a host wanting native calls makes them itself. The cli and platform
profiles carry it on Linux and macOS. A Windows build (another calling convention) and the
wasm build carry the module but every verb refuses `CXER7804 E_FFI_PROFILE`.

## §6. Error codes

| Code | Name | Meaning |
|---|---|---|
| `CXER7800` | `E_FFI_LOAD` | the library does not load (the loader's message) |
| `CXER7801` | `E_FFI_SYMBOL` | the library has no such symbol |
| `CXER7802` | `E_FFI_SIGNATURE` | a kind outside §3, or a signature past its counts |
| `CXER7803` | `E_FFI_CLOSED` | the library is closed |
| `CXER7804` | `E_FFI_PROFILE` | this build calls no C function in process (§5) |

## §7. Conformance

`conformance/stdlib/ffi.cxd` (cx-core-code#185): every verb refused without the grant
(`CXER0271` naming `ffi`); a library that does not load, a missing symbol, a kind outside
the set, a past-count signature, a wrong arity or kind; calls into the C library — `labs`,
`cos`, `strlen` — each kind round tripping; and `vcx/tests/ffi_call_test.v`, which builds a
test library from C with the system compiler and calls idiom 190's
`void scale(double *a, int n)` and an `int64_t` array summer, the arrays answered as the
C function left them. The embed profile's refusal is the profile gate's `ffi` probe.

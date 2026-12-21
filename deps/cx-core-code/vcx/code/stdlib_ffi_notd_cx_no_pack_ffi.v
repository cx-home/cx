@[has_globals]
module code

import cx
import sync

// stdlib_ffi_notd_cx_no_pack_ffi.v — cx-stdlib/ffi: calling a C function in
// process (cx-core-code#185; the owner's ruling (b) of 2026-10-23;
// spec/03-approved/stdlib/ffi.md). A library is loaded with dlopen, a symbol
// bound to a signature from the CLOSED set (ffi.md §3), and called through
// cx_ffi.c's one call shape. Every verb but close is charged the `ffi`
// capability (deny-by-default, not in --allow-common: native code runs with
// the process's whole authority). The `ffi` pack is compiled out of the embed
// profile (-d cx_no_pack_ffi) and the wasm build answers every verb by refusal.

#include "cx_ffi.c"

fn C.cx_ffi_call_i(f voidptr, i &i64, d &f64) i64
fn C.cx_ffi_call_d(f voidptr, i &i64, d &f64) f64
fn C.cx_ffi_dlopen(path &char) voidptr
fn C.cx_ffi_dlsym(h voidptr, name &char) voidptr
fn C.cx_ffi_dlclose(h voidptr) int
fn C.cx_ffi_dlerror() &char

const ffi_e_load = 'cx-err:CXER7800'
const ffi_e_symbol = 'cx-err:CXER7801'
const ffi_e_signature = 'cx-err:CXER7802'
const ffi_e_closed = 'cx-err:CXER7803'
const ffi_e_profile = 'cx-err:CXER7804'

// the kinds of ffi.md §3: returns void / i64 / f64; parameters i64, f64,
// string and an array of f64 or i64 (a pointer and its length)
const ffi_ret_kinds = ['void', 'i64', 'f64']
const ffi_param_kinds = ['i64', 'f64', 'string', 'f64-array', 'i64-array']
const ffi_max_args = 6
const ffi_max_regs = 8

struct FfiLib {
mut:
	h    voidptr
	path string
	open bool
}

struct FfiFn {
	f      voidptr
	lib    int
	name   string
	ret    string
	params []string
}

__global (
	g_ffi_mu   = sync.new_mutex()
	g_ffi_libs map[int]&FfiLib
	g_ffi_fns  map[int]&FfiFn
	g_ffi_next int
)

fn ffi_err(ecode string, msg string) cx.Node {
	return mk_err(ecode, msg)
}

fn ffi_attr(n cx.Node, head string, name string) ?string {
	if !n.is_element() {
		return none
	}
	el := n.element_head()
	if el.name != head {
		return none
	}
	for a in el.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return none
}

fn ffi_id(n cx.Node, head string) ?int {
	s := ffi_attr(n, head, 'id') or { return none }
	return s.int()
}

fn ffi_str(n cx.Node) ?string {
	if n.is_scalar_node() && n.scalar_value().is_string() {
		return n.scalar_value().string_value()
	}
	return none
}

// ffi_build_calls_c: the cli and platform builds on Linux and macOS; never
// Windows (another calling convention) or the wasm build (ffi.md §5)
fn ffi_build_calls_c() bool {
	$if windows {
		return false
	}
	$if wasm32_emcc ? {
		return false
	}
	return true
}

// ffi_stdlib_builtin answers the ffi- natives; none for any other name
fn ffi_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('ffi-') {
		return none
	}
	if !ffi_build_calls_c() {
		return ffi_err(ffi_e_profile, 'E_FFI_PROFILE: \$${name.replace_once('ffi-', 'ffi:')}: this build calls no C function in process (ffi.md §5: the cli and platform builds on Linux and macOS)')
	}
	return match name {
		'ffi-open' { ffi_open(args) }
		'ffi-fn' { ffi_fn(args) }
		'ffi-call' { ffi_call(args) }
		'ffi-close' { ffi_close(args) }
		else { none }
	}
}

fn ffi_open(args []cx.Node) ?cx.Node {
	if args.len != 1 {
		return none
	}
	// The grant is checked before any operand is read (ffi.md §4: an
	// ungranted call refuses CXER0271 whatever its arguments are).
	what := ffi_str(args[0]) or { '' }
	if d := cap_guard('ffi', 'ffi open ${what}') {
		return d
	}
	path := ffi_str(args[0]) or {
		note_operand_fault('ffi', 'ffi-', 'string', args[0])
		return none
	}
	if path.contains('\0') {
		return ffi_err('cx-err:CXER0100', 'E_OPERAND_KIND: ffi:open: the path holds a NUL byte')
	}
	h := C.cx_ffi_dlopen(&char(path.clone().str))
	if isnil(h) {
		msg := unsafe { cstring_to_vstring(C.cx_ffi_dlerror()) }
		return ffi_err(ffi_e_load, 'E_FFI_LOAD: ffi:open ${path}: ${msg}')
	}
	g_ffi_mu.lock()
	g_ffi_next++
	id := g_ffi_next
	g_ffi_libs[id] = &FfiLib{
		h:    h
		path: path
		open: true
	}
	g_ffi_mu.unlock()
	return cx.mk_element(cx.Element{
		name:  'ffi-lib'
		attrs: [cx.Attribute{
			name:  'id'
			value: cx.sv_of(i64(id))
		}, cx.Attribute{
			name:  'path'
			value: cx.sv_string(path)
		}]
	})
}

// ffi_sig reads a signature: a sequence of atoms, the return kind first
fn ffi_sig(n cx.Node) !(string, []string) {
	items := iterate(n)
	if items.len == 0 {
		return error('the signature is empty — write (:RET, :PARAM, …), the return kind first')
	}
	mut kinds := []string{}
	for it in items {
		if !(it.is_scalar_node() && it.scalar_kind() == cx.ScalarType.atom_type) {
			return error('a signature kind is an atom (:i64, :f64, …), got ${operand_kind_label(it)}')
		}
		kinds << it.scalar_value().string_value().trim_left(':')
	}
	ret := kinds[0]
	params := kinds[1..].clone()
	if ret !in ffi_ret_kinds {
		return error('the return kind :${ret} is not in the set (:void, :i64, :f64)')
	}
	if params.len > ffi_max_args {
		return error('${params.len} parameters — at most ${ffi_max_args}')
	}
	mut ni := 0
	mut nd := 0
	for p in params {
		if p !in ffi_param_kinds {
			return error('the parameter kind :${p} is not in the set (:i64, :f64, :string, :f64-array, :i64-array)')
		}
		match p {
			'f64' { nd++ }
			'f64-array', 'i64-array' { ni += 2 }
			else { ni++ }
		}
	}
	if ni > ffi_max_regs || nd > ffi_max_regs {
		return error('the signature needs ${ni} integer and ${nd} double C parameters — at most ${ffi_max_regs} of each')
	}
	return ret, params
}

fn ffi_fn(args []cx.Node) ?cx.Node {
	if args.len != 3 {
		return none
	}
	what := ffi_str(args[1]) or { '' }
	if d := cap_guard('ffi', 'ffi fn ${what}') {
		return d
	}
	lid := ffi_id(args[0], 'ffi-lib') or {
		note_operand_fault('ffi', 'ffi-', 'ffi-lib handle', args[0])
		return none
	}
	sym := ffi_str(args[1]) or {
		note_operand_fault('ffi', 'ffi-', 'string', args[1])
		return none
	}
	ret, params := ffi_sig(args[2]) or {
		return ffi_err(ffi_e_signature, 'E_FFI_SIGNATURE: ffi:fn ${sym}: ${err.msg()} (ffi.md §3)')
	}
	g_ffi_mu.lock()
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	lib := unsafe { if lid in g_ffi_libs { g_ffi_libs[lid] } else { &FfiLib(nil) } }
	g_ffi_mu.unlock()
	if isnil(lib) || !lib.open {
		return ffi_err(ffi_e_closed, 'E_FFI_CLOSED: ffi:fn ${sym}: the library is closed')
	}
	f := C.cx_ffi_dlsym(lib.h, &char(sym.clone().str))
	if isnil(f) {
		return ffi_err(ffi_e_symbol, 'E_FFI_SYMBOL: ffi:fn: ${lib.path} has no symbol ${sym}')
	}
	g_ffi_mu.lock()
	g_ffi_next++
	id := g_ffi_next
	g_ffi_fns[id] = &FfiFn{
		f:      f
		lib:    lid
		name:   sym
		ret:    ret
		params: params
	}
	g_ffi_mu.unlock()
	return cx.mk_element(cx.Element{
		name:  'ffi-fn'
		attrs: [cx.Attribute{
			name:  'id'
			value: cx.sv_of(i64(id))
		}, cx.Attribute{
			name:  'name'
			value: cx.sv_string(sym)
		}, cx.Attribute{
			name:  'sig'
			value: cx.sv_string(':${ret}' + params.map(' :' + it).join(''))
		}]
	})
}

fn ffi_call(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return none
	}
	what := ffi_attr(args[0], 'ffi-fn', 'name') or { '' }
	if d := cap_guard('ffi', 'ffi call ${what}') {
		return d
	}
	fid := ffi_id(args[0], 'ffi-fn') or {
		note_operand_fault('ffi', 'ffi-', 'ffi-fn handle', args[0])
		return none
	}
	g_ffi_mu.lock()
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	fnp := unsafe { if fid in g_ffi_fns { g_ffi_fns[fid] } else { &FfiFn(nil) } }
	lib := if isnil(fnp) { unsafe { &FfiLib(nil) } } else { g_ffi_libs[fnp.lib] or { unsafe { nil } } }
	g_ffi_mu.unlock()
	if isnil(fnp) || isnil(lib) || !lib.open {
		return ffi_err(ffi_e_closed, 'E_FFI_CLOSED: ffi:call: the function\'s library is closed')
	}
	cargs := args[1..]
	if cargs.len != fnp.params.len {
		return ffi_err('cx-err:CXER0100', 'E_ARG: ffi:call ${fnp.name}: expected ${fnp.params.len} argument(s), got ${cargs.len}')
	}
	mut iv := [8]i64{}
	mut dv := [8]f64{}
	mut ni := 0
	mut nd := 0
	mut keep := []string{}
	mut fbufs := [][]f64{}
	mut ibufs := [][]i64{}
	mut order := []u8{} // `f` / `i` per array parameter, in order
	for k, p in fnp.params {
		a := cargs[k]
		bad := 'E_ARG: ffi:call ${fnp.name}: argument ${k + 1} is ${operand_kind_label(a)} — the signature takes :${p}'
		match p {
			'i64' {
				if !(a.is_scalar_node() && a.scalar_value().is_int()) {
					return ffi_err('cx-err:CXER0100', bad)
				}
				iv[ni] = a.scalar_value().int_value()
				ni++
			}
			'f64' {
				f := math_arg_f64(a) or { return ffi_err('cx-err:CXER0100', bad) }
				clear_operand_fault()
				dv[nd] = f
				nd++
			}
			'string' {
				s := ffi_str(a) or { return ffi_err('cx-err:CXER0100', bad) }
				if s.contains('\0') {
					return ffi_err('cx-err:CXER0100', 'E_ARG: ffi:call ${fnp.name}: argument ${k + 1} holds a NUL byte')
				}
				c := s.clone()
				keep << c
				iv[ni] = i64(voidptr(c.str))
				ni++
			}
			'f64-array' {
				mut buf := []f64{}
				for it in iterate(a) {
					f := math_arg_f64(it) or { return ffi_err('cx-err:CXER0100', bad) }
					clear_operand_fault()
					buf << f
				}
				fbufs << buf
				iv[ni] = if buf.len > 0 { i64(u64(buf.data)) } else { i64(0) }
				iv[ni + 1] = i64(buf.len)
				ni += 2
				order << `f`
			}
			else {
				mut buf := []i64{}
				for it in iterate(a) {
					if !(it.is_scalar_node() && it.scalar_value().is_int()) {
						return ffi_err('cx-err:CXER0100', bad)
					}
					buf << it.scalar_value().int_value()
				}
				ibufs << buf
				iv[ni] = if buf.len > 0 { i64(u64(buf.data)) } else { i64(0) }
				iv[ni + 1] = i64(buf.len)
				ni += 2
				order << `i`
			}
		}
	}
	ret := match fnp.ret {
		'f64' {
			cx.mk_float(C.cx_ffi_call_d(fnp.f, &iv[0], &dv[0]))
		}
		'i64' {
			cx.mk_int(C.cx_ffi_call_i(fnp.f, &iv[0], &dv[0]))
		}
		else {
			C.cx_ffi_call_i(fnp.f, &iv[0], &dv[0])
			cx.mk_null()
		}
	}
	_ = keep.len
	if order.len == 0 {
		return ret
	}
	// an array parameter: the answer is (RETURN, ARRAY…), each array as the
	// C function left its buffer (ffi.md §3)
	mut out := [ret]
	mut fi := 0
	mut ii := 0
	for o in order {
		if o == `f` {
			out << arr_native_rebuild(fbufs[fi].map(cx.mk_float(it)))
			fi++
		} else {
			out << arr_native_rebuild(ibufs[ii].map(cx.mk_int(it)))
			ii++
		}
	}
	return fp_mk_seq(out)
}

fn ffi_close(args []cx.Node) ?cx.Node {
	if args.len != 1 {
		return none
	}
	lid := ffi_id(args[0], 'ffi-lib') or {
		note_operand_fault('ffi', 'ffi-', 'ffi-lib handle', args[0])
		return none
	}
	g_ffi_mu.lock()
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	mut lib := unsafe { if lid in g_ffi_libs { g_ffi_libs[lid] } else { &FfiLib(nil) } }
	if !isnil(lib) && lib.open {
		lib.open = false
		C.cx_ffi_dlclose(lib.h)
	}
	g_ffi_mu.unlock()
	return cx.mk_null()
}

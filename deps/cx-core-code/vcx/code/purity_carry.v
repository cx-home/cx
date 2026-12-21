@[has_globals]
module code

import os
import sync

// purity_carry.v — a `cx build --native` executable carries the purity rows
// its start-up reads (cx-home/cx-core-code#268: OUT's idle memory at parity
// with the Go twin). A built program compiles its defs where they load, and
// the compiler asks builtin_is_impure of each builtin a def calls
// (compiled_def.v): its first question built the whole closed table —
// builtin_purity_table, 376 rows, and capability_gated_rows' fold of every
// gated primitive into it — the map, its keys and 16 KB of code no other step
// of the start-up enters, for the three or four builtins the program names.
//
// The training run of `cx build --native` (CX_NATIVE_EMIT) compiles the same
// defs, and records each name it asks with the table's answer in
// <emit>/purity.txt, one line a name: `i<name>` (an impure row), `p<name>` (a
// row not impure), `-<name>` (no row). The build carries the lines in OUT's
// modules section (payload_purity_key); OUT answers a carried name from them
// and builds the table at the first name it does not carry. A name with no
// row still asks the Ring-2 seam (ring2_is_impure), as the table's reader
// does. CX_PURITY_CARRY=0 in OUT reads the table for every name (the A/B arm).

// payload_purity_key is the key the rows travel under in a built executable's
// modules section: no module key holds a NUL.
pub const payload_purity_key = '\x00builtin-purity'

// g_carried_purity: a built executable's carried rows, name -> `i` / `p` /
// `-`; empty in every other process. Written once by set_carried_purity
// (set_bundled_modules), before the program runs; read only after.
__global g_carried_purity = map[string]u8{}

// g_purity_asked: the names the training run has recorded (purity_carry_note);
// g_purity_asked_mu is made in init() (stdlib_codec.v), with g_bpr_mu
__global (
	g_purity_asked    map[string]bool
	g_purity_asked_mu &sync.Mutex
)

// set_carried_purity installs a built executable's carried rows.
fn set_carried_purity(data string) {
	if os.getenv('CX_PURITY_CARRY') == '0' {
		return
	}
	t0 := start_trace_t()
	mut m := map[string]u8{}
	for line in data.split('\n') {
		if line.len > 1 {
			m[line[1..]] = line[0]
		}
	}
	g_carried_purity = m.move()
	start_trace_mark('purity carried', '${g_carried_purity.len}', t0)
}

// purity_carried answers NAME's carried row: `i`, `p` or `-`; 0 when the
// executable carries none for it.
@[inline]
fn purity_carried(name string) u8 {
	if g_carried_purity.len == 0 {
		return 0
	}
	return g_carried_purity[name] or { u8(0) }
}

// purity_carry_note records NAME's row ROW in the training run's purity.txt,
// once a name.
fn purity_carry_note(name string, row u8) {
	g_purity_asked_mu.@lock()
	defer {
		g_purity_asked_mu.unlock()
	}
	if name in g_purity_asked || name.contains('\n') || name == '' {
		return
	}
	g_purity_asked[name] = true
	mut f := os.open_append(os.join_path(const_fold_emit_dir, 'purity.txt')) or { return }
	defer {
		f.close()
	}
	f.write_string('${rune(row)}${name}\n') or {}
}

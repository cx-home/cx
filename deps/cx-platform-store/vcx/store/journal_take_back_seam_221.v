@[has_globals]
module store

import cx
import cxstore

// https://github.com/cx-home/cx-platform-store/issues/221, tests only: between an append-all's
// failed commit write and its take-back (the op-lock let go), one append through another
// handle — the race a take-back must not lose an entry to (design-store216e 12:08)
struct JrnTakeBackSeam {
mut:
	on   bool
	fail bool // the other handle's commit write fails too
	j    cx.Node
	ev   cx.Node
	at   cx.Node
	out  cx.Node
}

__global g_jrn_take_back_seam = JrnTakeBackSeam{}

fn jrn_take_back_seam_221() {
	if !g_jrn_take_back_seam.on {
		return
	}
	g_jrn_take_back_seam.on = false
	if g_jrn_take_back_seam.fail {
		cxstore.fail_next_log_write()
	}
	g_jrn_take_back_seam.out = journal_stdlib_builtin('journal-append', [g_jrn_take_back_seam.j,
		g_jrn_take_back_seam.ev, g_jrn_take_back_seam.at]) or { cx.mk_null() }
}

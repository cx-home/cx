@[has_globals]
module code

import cx
import os
import sync

// fused_write_join.v — https://github.com/cx-home/cx-private/issues/2052 (reverse-complement's
// peak, 1.205 of Go's on box-p): a write of joined chunks written in place,
//
//   [$io:write-string OUT [$strings:join [$strings:chunks X K] SEP]]
//
// with X a name, a translate over a reverse over a replace written in place, or a slice of that
// one — every operand a name or a literal. The joined text is read by the write and by nothing
// else, and the translated text by the join alone: no binding, member or answer holds either. The
// walker makes both texts itself (str_fstr_revtr_in, str_join_pieces_in), hands the joined one
// to the write as the call's own path does, and keeps both blocks once the write answered: the
// next such write makes its texts in them (wj_buf / wj_put — a few blocks of up to
// write_join_keep bytes each, held for the process). Before, each 1 MiB chunk a recursion wrote
// on its way back left two dead texts of a MiB for the collector while it let one held chunk go:
// 55 MB of them lay over the 127 MB held before a collection ran (box-p: 195.1 MB resident, Go
// 161.9). The blocks are kept here, not freed: the collector pools a freed span at the free only
// under 128 KB (vgc_pool_merge_min), so a freed MiB waits for a sweep as a dead one does.
//
// The answer is the call's own over the same operands: any operand the fused texts do not take
// (a value that is not a plain ASCII string, a K or a slice bound that is not an int, an empty
// text) leaves the call to its own path (eval_write_join_own), names and literals read again.
// The blocks are kept only after a write that answered its null; an err leaves them to the
// collector. CX_WRITE_JOIN_OWN=0: the call's own path always (the path before).

// write_join_on: the fused write is on (CX_WRITE_JOIN_OWN=0 turns it off; read once)
const write_join_on = os.getenv('CX_WRITE_JOIN_OWN') != '0'

// write_join_trace: a line on stderr for every write that kept its blocks (a test's witness)
const write_join_trace = os.getenv('CX_WRITE_JOIN_TRACE') != ''

// write_join_min / write_join_keep: a block is kept for the next write when it is this long at
// least (a shorter text costs nothing to make again) and this long at most (a block kept is
// held for the process: four of 4 MiB at the most)
const write_join_min = 4096
const write_join_keep = 4 << 20
const write_join_slots = 4
const write_join_round = 65536

// g_write_join_owned counts the writes that kept their blocks (a test's witness);
// g_wj_bufs / g_wj_caps: the blocks kept, each with its size, under wj_mu (any thread's write
// takes and puts them; a block is one write's from its wj_buf to its wj_put).
__global (
	g_write_join_owned = u64(0)
	g_wj_bufs          []voidptr
	g_wj_caps          []int
)

const wj_mu = sync.new_mutex()

// wj_buf answers a block of N bytes or more for a text this write makes, its size, and whether
// it is one an earlier write kept (the smallest that fits) — else a new block, its size rounded
// up to write_join_round so the next write's texts, a few bytes longer or shorter, fit it. nil
// for a text too short or too long to keep a block for: it is made in a block of its own.
fn wj_buf(n int) (&u8, int, bool) {
	if n < write_join_min || n > write_join_keep {
		return unsafe { nil }, 0, false
	}
	mut best := -1
	wj_mu.lock()
	for i, c in g_wj_caps {
		if c >= n && (best < 0 || c < g_wj_caps[best]) {
			best = i
		}
	}
	if best >= 0 {
		p := g_wj_bufs[best]
		c := g_wj_caps[best]
		g_wj_bufs.delete(best)
		g_wj_caps.delete(best)
		wj_mu.unlock()
		return unsafe { &u8(p) }, c, true
	}
	wj_mu.unlock()
	cap := (n + write_join_round - 1) / write_join_round * write_join_round
	return str_buf_unfilled(cap), cap, false
}

// wj_put keeps the block P of CAP bytes for a later write: a block no value of the program
// names (its text was made here and read by the join or the write alone). With every slot
// taken the smallest block kept is let go for a larger one.
fn wj_put(p voidptr, cap int) {
	if p == unsafe { nil } || cap < write_join_min || cap > write_join_keep {
		return
	}
	wj_mu.lock()
	if g_wj_bufs.len < write_join_slots {
		g_wj_bufs << p
		g_wj_caps << cap
	} else {
		mut least := 0
		for i, c in g_wj_caps {
			if c < g_wj_caps[least] {
				least = i
			}
		}
		if g_wj_caps[least] < cap {
			g_wj_bufs[least] = p
			g_wj_caps[least] = cap
		}
	}
	wj_mu.unlock()
}

// WjOwn is the texts a fused write made and their blocks: the joined text the write reads, and
// the translated text the join read ('' when X is a name).
struct WjOwn {
mut:
	joined     string
	joined_cap int
	made       string
	made_cap   int
	// again: how many of the two texts were made in a block an earlier write kept
	again int
}

// wj_fwd reports whether PC is a call of NARGS unlabelled arguments of the def that forwards to
// the native TARGET, under the conditions its native answers the call (fwd_target_answers) —
// REST for a def whose last parameter is a rest parameter (strings:translate).
fn wj_fwd(pc &cx.ProgramCall, target string, nargs int, rest bool, mut env MatchEnv) bool {
	if pc.path().len != 0 || pc.args().len != nargs || pc.fallible() || pc.must_succeed()
		|| pc.name.starts_with(builtin_escape_prefix) || env.bind_has(pc.name) {
		return false
	}
	p := closure_ptr_of(pc.name, &env)
	if p == unsafe { nil } {
		return false
	}
	t := if rest { closure_forward_target_of(p, true) } else { closure_forward_target(p) }
	return t == target && fwd_target_answers(p, target, nargs, pc.arg_labels(), mut env)
}

// wj_fstr_shape reports whether T is `[$strings:translate [$strings:reverse [$strings:replace S
// RF RT]] FROM TO]` with S, RF, RT, FROM and TO names or literals.
fn wj_fstr_shape(t &cx.ProgramCall, mut env MatchEnv) bool {
	if t.args().len != 3 || t.args()[0] !is cx.ProgramCall || !prog_plain_read(t.args()[1])
		|| !prog_plain_read(t.args()[2]) || !wj_fwd(t, 'str-translate', 3, true, mut env) {
		return false
	}
	rv := t.args()[0] as cx.ProgramCall
	if rv.args().len != 1 || rv.args()[0] !is cx.ProgramCall
		|| !wj_fwd(&rv, 'str-reverse', 1, false, mut env) {
		return false
	}
	rp := rv.args()[0] as cx.ProgramCall
	return rp.args().len == 3 && prog_plain_read(rp.args()[0]) && prog_plain_read(rp.args()[1])
		&& prog_plain_read(rp.args()[2]) && wj_fwd(&rp, 'str-replace', 3, false, mut env)
}

// write_join_shape reads eval_call's call C (two arguments, the second a call, its name ending
// in write-string) and answers 0 when it is not a write of joined chunks written in place, 1
// when X is a name or a literal, 2 when X is the translate over reverse over replace, 3 when X
// is a slice of that one between names or literals. It reads no value.
fn write_join_shape(c &cx.ProgramCall, mut env MatchEnv) u8 {
	if !write_join_on || !prog_plain_read(c.args()[0])
		|| !wj_fwd(c, 'io-write-string', 2, false, mut env) {
		return 0
	}
	j := c.args()[1] as cx.ProgramCall
	if j.args().len != 2 || j.args()[0] !is cx.ProgramCall || !prog_plain_read(j.args()[1])
		|| !wj_fwd(&j, 'str-join', 2, false, mut env) {
		return 0
	}
	ch := j.args()[0] as cx.ProgramCall
	if ch.args().len != 2 || !prog_plain_read(ch.args()[1])
		|| !wj_fwd(&ch, 'str-chunks', 2, false, mut env) {
		return 0
	}
	x := ch.args()[0]
	if prog_plain_read(x) {
		return 1
	}
	if x !is cx.ProgramCall {
		return 0
	}
	xc := x as cx.ProgramCall
	if wj_fstr_shape(&xc, mut env) {
		return 2
	}
	if xc.args().len == 3 && xc.args()[0] is cx.ProgramCall && prog_plain_read(xc.args()[1])
		&& prog_plain_read(xc.args()[2]) && wj_fwd(&xc, 'str-slice', 3, false, mut env) {
		t := xc.args()[0] as cx.ProgramCall
		if wj_fstr_shape(&t, mut env) {
			return 3
		}
	}
	return 0
}

// wj_int answers an int operand the strings natives read as itself (s_arg_int: an int in the
// int range); none for any other value — a float, a big int — which the call's own path reads.
fn wj_int(n cx.Node) ?i64 {
	if !n.is_scalar_node() {
		return none
	}
	v := n.scalar_value()
	if v.kind() != .int_kind {
		return none
	}
	x := v.int_value()
	if x < -2147483648 || x > 2147483647 {
		return none
	}
	return x
}

// wj_make makes the texts of a call write_join_shape answered KIND for (wj_make_in); none
// when an operand is one the fused texts do not take — nothing was written, and a block
// already taken goes back for a later write.
fn wj_make(c &cx.ProgramCall, kind u8, mut env MatchEnv) ?WjOwn {
	mut own := WjOwn{}
	if wj_make_in(c, kind, mut env, mut own) {
		return own
	}
	wj_keep(own)
	return none
}

// wj_make_in is wj_make's work: the operands read (names and literals — reading them again
// does nothing else), then the texts made from their values (wj_texts): X's text — a
// plain ASCII string (kind 1), the translate over reverse over replace in a block of this
// write's (str_fstr_revtr_in, as native_fstr_host asks str_fstr_revtr; kinds 2 and 3), cut as
// the slice cuts it (kind 3: the bytes between the bounds, where they lie) — and its pieces of K
// joined by SEP in a second block (str_join_pieces_in, the join's own text over the chunks of an
// ASCII string). false: an operand the fused texts do not take.
fn wj_make_in(c &cx.ProgramCall, kind u8, mut env MatchEnv, mut own WjOwn) bool {
	j := c.args()[1] as cx.ProgramCall
	ch := j.args()[0] as cx.ProgramCall
	mut x := ''
	mut rf := ''
	mut rt := ''
	mut from := ''
	mut to := ''
	mut start := i64(0)
	mut end := i64(0)
	if kind == 1 {
		xv := eval_call_arg(ch.args()[0], mut env) or { return false }
		x = fstr_text(xv) or { return false }
	} else {
		xc := ch.args()[0] as cx.ProgramCall
		t := if kind == 3 { xc.args()[0] as cx.ProgramCall } else { xc }
		rv := t.args()[0] as cx.ProgramCall
		rp := rv.args()[0] as cx.ProgramCall
		sv := eval_call_arg(rp.args()[0], mut env) or { return false }
		rfv := eval_call_arg(rp.args()[1], mut env) or { return false }
		rtv := eval_call_arg(rp.args()[2], mut env) or { return false }
		fv := eval_call_arg(t.args()[1], mut env) or { return false }
		tv := eval_call_arg(t.args()[2], mut env) or { return false }
		x = fstr_text(sv) or { return false }
		rf = fstr_text(rfv) or { return false }
		rt = fstr_text(rtv) or { return false }
		from = fstr_text(fv) or { return false }
		to = fstr_text(tv) or { return false }
		if kind == 3 {
			av := eval_call_arg(xc.args()[1], mut env) or { return false }
			bv := eval_call_arg(xc.args()[2], mut env) or { return false }
			start = wj_int(av) or { return false }
			end = wj_int(bv) or { return false }
		}
	}
	kv := eval_call_arg(ch.args()[1], mut env) or { return false }
	sepv := eval_call_arg(j.args()[1], mut env) or { return false }
	k := wj_int(kv) or { return false }
	sep := fstr_text(sepv) or { return false }
	return wj_texts(kind, x, rf, rt, from, to, start, end, k, sep, mut own)
}

// wj_texts makes a fused write's texts from its operands' values, the texts and blocks noted
// in OWN as they are made — wj_make_in's work for the walker's call, and the native code's
// site of the same write (native_wjoin_nodes): X is the text itself (kind 1, a plain ASCII
// string) or the replace's text S (kinds 2 and 3: the translate over reverse over replace made
// in a block of this write's, str_fstr_revtr_in), cut between START and END as the slice cuts
// it (kind 3), and its pieces of K joined by SEP in a second block (str_join_pieces_in).
// false: an operand the fused texts do not take; a block already taken is noted in OWN.
fn wj_texts(kind u8, x string, rf string, rt string, from string, to string, start0 i64, end0 i64, k i64, sep string, mut own WjOwn) bool {
	if !fstr_strings_linked() {
		return false
	}
	mut text := x
	if kind == 1 {
		if !str_all_ascii(text) {
			return false
		}
	} else {
		if rf.len == 0 || from.len == 0 || from.len != to.len || !ascii7(from) || !ascii7(to) {
			return false
		}
		dp, dc, dagain := wj_buf(x.len + 1)
		made := str_fstr_revtr_in(x, rf, rt, from, to, dp, dc) or {
			wj_put(dp, dc)
			return false
		}
		own.made = made
		if voidptr(made.str) == voidptr(dp) {
			own.made_cap = dc
			if dagain {
				own.again++
			}
		} else {
			// a block of its own (a replace's text, or a text no block is kept for)
			own.made_cap = made.len + 1
			wj_put(dp, dc)
		}
		text = made
		if kind == 3 {
			mut start := start0
			mut end := end0
			// str_slice_text's bounds over an ASCII text: its code points are its bytes
			if start < 1 {
				start = 1
			}
			if end > i64(made.len) {
				end = i64(made.len)
			}
			if start > i64(made.len) || end < start {
				return false
			}
			text = unsafe { tos(made.str + int(start - 1), int(end - start + 1)) }
		}
	}
	if k < 1 || text.len == 0 {
		return false
	}
	need := i64(text.len) + ((i64(text.len) + k - 1) / k) * i64(sep.len) + 1
	if need >= i64(max_i32) {
		return false
	}
	jp, jc, jagain := wj_buf(int(need))
	joined := str_join_pieces_in(text, k, sep, jp, jc) or {
		wj_put(jp, jc)
		return false
	}
	own.joined = joined
	if voidptr(joined.str) == voidptr(jp) {
		own.joined_cap = jc
		if jagain {
			own.again++
		}
	} else {
		own.joined_cap = joined.len + 1
		wj_put(jp, jc)
	}
	return true
}

// wj_keep keeps a fused write's blocks for a later write: the translated text's index leaves
// the table first (str_fstr_revtr noted it; the next text made at its address must not read
// it). Nothing else names either text — they were made here, read by the join and the write,
// and are no value of the program.
fn wj_keep(own WjOwn) {
	if own.made.len > 0 {
		str_idx_forget(own.made)
		wj_put(own.made.str, own.made_cap)
	}
	if own.joined.len > 0 {
		wj_put(own.joined.str, own.joined_cap)
	}
}

// wj_give_back is wj_keep after a write that answered, counted and traced.
fn wj_give_back(own WjOwn) {
	g_write_join_owned++
	if write_join_trace {
		eprintln('cx-write-join: kept joined ${own.joined.len} made ${own.made.len} again ${own.again}')
	}
	wj_keep(own)
}

// eval_write_join is the fused write for a call write_join_shape answered KIND for (not 0): the
// texts made (wj_make), then the call's own path from its evaluated arguments on — OUT read, an
// err OUT the call's answer, the write dispatched as eval_call dispatches it — and the blocks
// kept for the next write when the write answered its null. Its own frame, reached by a bare return
// (eval_join_find_all_text's note).
@[noinline]
fn eval_write_join(c &cx.ProgramCall, kind u8, mut env MatchEnv) !cx.Node {
	own := wj_make(c, kind, mut env) or { return eval_write_join_own(c, mut env) }
	outv := eval_call_arg(c.args()[0], mut env)!
	args := [outv, s_str(own.joined)]
	if outv.is_element() && is_err_value(outv) && !call_arg_binds_err_param(*c, 0, env) {
		return call_err_arg_answer(*c, args, outv, mut env)
	}
	res := eval_call_dispatch(*c, args, mut env)!
	if res.is_scalar_node() && res.scalar_value().is_null() {
		wj_give_back(own)
	}
	return res
}

// eval_write_join_tail is eval_write_join for eval_call_tail (a def whose body ends in the
// write), in its own frame.
@[noinline]
fn eval_write_join_tail(c &cx.ProgramCall, kind u8, mut env MatchEnv) !TailResult {
	return TailResult{
		value: eval_write_join(c, kind, mut env)!
	}
}

// eval_write_join_own is the call's own path for a fused write that made no texts —
// eval_call's over the same arguments in the same order (eval_join_find_all_text_own's note:
// the write is a def, so no special head; write_join_shape refuses a `$builtin:` escape and a
// call that must succeed).
fn eval_write_join_own(c &cx.ProgramCall, mut env MatchEnv) !cx.Node {
	args := [eval_call_arg(c.args()[0], mut env)!, eval_call_arg(c.args()[1], mut env)!]
	for ai, a in args {
		if a.is_element() && is_err_value(a) && !call_arg_binds_err_param(*c, ai, env) {
			return call_err_arg_answer(*c, args, a, mut env)
		}
	}
	return eval_call_dispatch(*c, args, mut env)
}

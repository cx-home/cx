@[has_globals]
module store

import code { caps_set_all, is_err_value, mk_err, render_canonical, ring2_registry_seal }
import cx
import cxstore
import encoding.hex
import net
import os
import sync

// https://github.com/cx-home/cx-platform-store/issues/188 (SOUNDNESS): a journal written on a
// file:// store takes the run lane by default — its entries are frames in run records and a run
// head in the store's run directory; a laned commit moves no head alias and writes no entry
// alias. A client that mounts that store over a store wire composes its journal reads and
// appends from the daemon's aliases and documents, so it read the journal EMPTY and its append
// wrote a SECOND seq 1 with prev-hash genesis: two histories of one stream, no error.
//
// DESIGN-188 step 1: every wire refuses such a stream with ONE code, CXER5029
// E_XSP_STORE_JOURNAL_LANE. The wires with a daemon: the XSP store profile (cx-store://,
// cx-store+xsp://; a real listener and the real client session here) and the profile op path
// the cx-store+grpc(s):// adapter routes through (svc_profile_data_op; a loopback transport
// here). The http plane is retired (store_remote_parse refuses it); an s3:// store has no daemon
// and never holds laned entries (jrn_run_lane_takes keeps every remote mount off the lane, and
// the lane writes only to mem:// and pack backends).
//
// Rows, on both daemon wires unless named:
//  1. head, head-fresh, read, since, slice of a laned stream: the file:// answer or CXER5029 —
//     never an empty journal (red on store main d9f2e912: ());
//  2. append: seq 4 after 3 with prev-hash = seq 3's hash, or CXER5029, and the file:// store
//     reads the same entries after; append-all refuses with a code and writes nothing;
//  5. verify: never valid='true' over a range it did not read;
//  a stream in the documents form in the same store reads and appends as before;
//  (xsp) a store written by a journal that closed, then served from a fresh mount (no mark);
//  (xsp) a stream that takes the lane after the client attached refuses at its next operation;
//  (both) the exchanges of one append and of the reads on a store with no laned entries are
//  printed (X188 EXCHANGES) — the same before the fix and after it (DESIGN-188 rule 2).

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

const sl188_stream = 'vendor/records'
const sl188_tenant = 'tenant-1'
const sl188_code = 'cx-err:CXER5029'

__global g_sl188_sends = 0

fn sl188_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_sl188_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

fn sl188_ev(id string) cx.Node {
	return (cx.parse('[delta op=:create id="${id}"]') or { panic('parse') }).elements[0]
}

fn sl188_at_s(stream string) cx.Node {
	return cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:vendor-sync')),
		cx.mk_entry('authority', cx.mk_string('connector:vendor')),
		cx.mk_entry('stream', cx.mk_string(stream))])
}

fn sl188_at() cx.Node {
	return sl188_at_s(sl188_stream)
}

fn sl188_call(verb string, args []cx.Node) cx.Node {
	return journal_stdlib_builtin(verb, args) or { mk_err('cx-err:CXER0000', 'none: ${verb}') }
}

fn sl188_attach(h cx.Node) cx.Node {
	j := sl188_call('journal-attach', [h, cx.mk_string(sl188_tenant)])
	assert !is_err_value(j), 'attach: ${render_canonical(j)}'
	return j
}

fn sl188_err_code(r cx.Node) string {
	if is_err_value(r) && r.is_element() {
		return r.element().attr('code')
	}
	return ''
}

fn sl188_head_seq(j cx.Node, stream string) string {
	h := sl188_call('journal-head-fresh', [j, cx.mk_string(stream)])
	return if h.is_element() && !is_err_value(h) { jrn_entry_attr(h.element(), 'seq') } else { '' }
}

fn sl188_mount(root string) cx.Node {
	caps_set_all()
	local := store_open_impl('file://${root}/served', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	return local
}

fn sl188_laned_seq(local cx.Node, stream string) int {
	ms := store_for_guard(local) or { panic('store') }
	id := store_handle_of(local) or { panic('id') }
	seq, _ := jrn_run_dir_head(ms, id, sl188_tenant, stream)
	return seq
}

// the daemon's mount: a file:// store whose journal holds 3 entries on the run lane, and 2
// entries in the documents form (the lane off) on a second stream, `plain`
fn sl188_laned_mount(root string) (cx.Node, cx.Node) {
	local := sl188_mount(root)
	jl := sl188_attach(local)
	r := sl188_call('journal-append-all', [jl, store_seq([sl188_ev('a1'), sl188_ev('a2'),
		sl188_ev('a3')]), sl188_at()])
	assert !is_err_value(r), 'append-all: ${render_canonical(r)}'
	// the precondition the rows read: the 3 entries are on the run lane
	assert sl188_laned_seq(local, sl188_stream) == 3, 'precondition: the 3 entries are laned'
	g_jrn_run_lane = false
	for id in ['p1', 'p2'] {
		pr := sl188_call('journal-append', [jl, sl188_ev(id), sl188_at_s('plain')])
		assert !is_err_value(pr), 'plain append: ${render_canonical(pr)}'
	}
	g_jrn_run_lane = true
	assert sl188_laned_seq(local, 'plain') == 0, 'precondition: plain is in the documents form'
	return local, jl
}

// the file:// answers, read on the daemon's own mount
struct Sl188Truth {
	head  string
	read2 string
	since string
	slice string
	hash3 string
}

// at_least: the first read is at seq 3; a second read after the wire's appends is at 3 or past
// it (https://github.com/cx-home/cx-platform-store/issues/175 step 2: an xsp daemon on
// store-journal-served takes the appends, 4 to 6)
fn sl188_truth(jl cx.Node, at_least bool) Sl188Truth {
	h := sl188_call('journal-head-fresh', [jl, cx.mk_string(sl188_stream)])
	hs := if h.is_element() { jrn_entry_attr(h.element(), 'seq') } else { '' }
	assert h.is_element() && (hs == '3' || (at_least && hs.int() > 3)), 'local head: ${render_canonical(h)}'
	return Sl188Truth{
		head:  render_canonical(h)
		read2: render_canonical(sl188_call('journal-read', [jl, cx.mk_int(2), cx.mk_string(sl188_stream)]))
		since: render_canonical(sl188_call('journal-since', [jl, cx.mk_int(1), cx.mk_string(sl188_stream)]))
		slice: render_canonical(sl188_call('journal-slice', [jl, cx.mk_int(1), cx.mk_int(3),
			cx.mk_string(sl188_stream)]))
		hash3: jrn_entry_attr(h.element(), 'hash')
	}
}

// row 1: each read answers the file:// answer, or the refusal's code
fn sl188_reads(wire string, jx cx.Node, t Sl188Truth) {
	s := cx.mk_string(sl188_stream)
	reads := {
		'journal-head-fresh': [[jx, s], [cx.mk_string(t.head)]]
		'journal-head':       [[jx, s], [cx.mk_string(t.head)]]
		'journal-read':       [[jx, cx.mk_int(2), s], [cx.mk_string(t.read2)]]
		'journal-since':      [[jx, cx.mk_int(1), s], [cx.mk_string(t.since)]]
		'journal-slice':      [[jx, cx.mk_int(1), cx.mk_int(3), s], [cx.mk_string(t.slice)]]
	}
	for verb, pair in reads {
		r := sl188_call(verb, pair[0])
		want := pair[1][0].string_value()
		got := render_canonical(r)
		assert got == want || sl188_err_code(r) == sl188_code, 'cx-platform-store#188 row 1 (${wire}): ${verb} over the wire on a journal holding 3 laned entries answers the file:// answer or refuses ${sl188_code} — got ${got}, file:// ${want}'
	}
}

// row 2: a single append chains from the true head, or refuses; append-all refuses with a code;
// the file:// store reads the same entries after
fn sl188_append(wire string, jx cx.Node, jl cx.Node, t Sl188Truth) {
	r := sl188_call('journal-append', [jx, sl188_ev('b1'), sl188_at()])
	if sl188_err_code(r) == '' {
		assert r.is_element(), 'append: ${render_canonical(r)}'
		assert jrn_entry_attr(r.element(), 'seq') == '4'
			&& jrn_entry_attr(r.element(), 'prev-hash') == t.hash3, 'cx-platform-store#188 row 2 (${wire}): an append over the wire on a journal at seq 3 chains from it (seq 4, prev-hash ${t.hash3}) or refuses — it wrote ${render_canonical(r)}'
	} else {
		assert sl188_err_code(r) == sl188_code, 'cx-platform-store#188 row 2 (${wire}): the append refused with ${sl188_err_code(r)}, not ${sl188_code}: ${render_canonical(r)}'
	}
	took := sl188_err_code(r) == ''
	ra := sl188_call('journal-append-all', [jx, store_seq([sl188_ev('c1'), sl188_ev('c2')]),
		sl188_at()])
	// https://github.com/cx-home/cx-platform-store/issues/175 step 2: a daemon on
	// store-journal-served runs the page itself — it chains from the true head
	took_all := sl188_err_code(ra) == ''
	if took_all {
		assert wire == 'xsp' && ra.is_element() && ra.element().items.len == 2, 'cx-platform-store#188 row 2 (${wire}): append-all over the wire on a laned journal refuses with a code, or (xsp, #175 step 2) chains from the true head: ${render_canonical(ra)}'
		first := ra.element().items[0]
		assert first.is_element() && jrn_entry_attr(first.element(), 'seq') == if took {
			'5'
		} else {
			'4'
		}, 'cx-platform-store#188 row 2 (${wire}): the served page chains from the true head: ${render_canonical(ra)}'
	} else {
		assert sl188_err_code(ra).starts_with('cx-err:CXER'), 'cx-platform-store#188 row 2 (${wire}): append-all over the wire on a laned journal refuses with a code: ${render_canonical(ra)}'
	}
	// the file:// store's own reads: its 3 entries (and the client's, when they were taken)
	assert sl188_head_seq(jl, sl188_stream) == '${3 + (if took { 1 } else { 0 }) + (if took_all { 2 } else { 0 })}', 'cx-platform-store#188 row 2 (${wire}): the file:// head after the wire append and append-all'
	one := sl188_call('journal-read', [jl, cx.mk_int(1), cx.mk_string(sl188_stream)])
	assert one.is_element() && jrn_entry_attr(one.element(), 'prev-hash') == jrn_genesis_prev, 'seq 1 is the first entry: ${render_canonical(one)}'
	assert render_canonical(sl188_call('journal-read', [jl, cx.mk_int(3), cx.mk_string(sl188_stream)])).contains('id=a3'), 'seq 3 is a3'
}

// row 5: verify over the wire is an err, or valid over the entries it read (3 or more)
fn sl188_verify(wire string, jx cx.Node) {
	v := sl188_call('journal-verify', [jx, cx.mk_map([cx.mk_entry('stream', cx.mk_string(sl188_stream))])])
	if sl188_err_code(v) != '' {
		return
	}
	assert v.is_element(), 'verify: ${render_canonical(v)}'
	if jrn_entry_attr(v.element(), 'valid') == 'true' {
		checked := jrn_entry_attr(v.element(), 'checked-to')
		assert checked != '' && checked.int() >= 3, 'cx-platform-store#188 row 5 (${wire}): verify answers valid over a journal of 3 laned entries it did not read: ${render_canonical(v)}'
	}
}

// a stream in the documents form, in the same store, reads and appends as before
fn sl188_plain(wire string, jx cx.Node, jl cx.Node) {
	p := cx.mk_string('plain')
	hx := sl188_call('journal-head-fresh', [jx, p])
	hl := sl188_call('journal-head-fresh', [jl, p])
	assert render_canonical(hx) == render_canonical(hl), 'cx-platform-store#188 (${wire}): a documents-form stream beside a laned one reads its head over the wire as file:// does: ${render_canonical(hx)} vs ${render_canonical(hl)}'
	assert render_canonical(sl188_call('journal-since', [jx, cx.mk_int(1), p])) == render_canonical(sl188_call('journal-since',
		[jl, cx.mk_int(1), p])), 'since over the wire = file:// on the documents-form stream'
	r := sl188_call('journal-append', [jx, sl188_ev('p-wire-${wire.len}'), sl188_at_s('plain')])
	assert !is_err_value(r) && r.is_element(), 'cx-platform-store#188 (${wire}): an append on the documents-form stream takes: ${render_canonical(r)}'
	assert jrn_entry_attr(r.element(), 'prev-hash') == jrn_entry_attr(hl.element(), 'hash'), 'it chains from the head'
	v := sl188_call('journal-verify', [jx, cx.mk_map([cx.mk_entry('stream', p)])])
	assert v.is_element() && jrn_entry_attr(v.element(), 'valid') == 'true', 'verify of the documents-form stream over the wire: ${render_canonical(v)}'
}

// ── the profile op path (the cx-store+grpc(s):// adapter) ──

struct Sl188Loopback {
	daemon cx.Node
}

fn (t &Sl188Loopback) send(op string, query string, body string) (int, string, bool) {
	g_sl188_sends++
	mut qp := map[string]string{}
	if query != '' {
		for part in query.split('&') {
			kv := part.split('=')
			if kv.len == 2 {
				qp[kv[0]] = kv[1]
			}
		}
	}
	resp := svc_profile_data_op(grpc_synth_req(op, '', body, qp, '', ''), t.daemon, op)
	mut status := 0
	if resp.is_element() {
		status = sw_attr(resp.element(), 'status').int()
	}
	return status, svc_response_body(resp), true
}

fn sl188_profile_client(daemon cx.Node, tag string) cx.Node {
	rb, _, _ := store_remote_parse('cx-store+grpc://loopback:1/${tag}/')
	mut ms := &MemStore{
		url:         'cx-store+grpc://loopback:1/${tag}/'
		backend:     'cx-store'
		encoding:    'cxbin'
		compression: 'none'
		is_open:     true
		op_lock:     sync.new_mutex()
		remote:      rb
		obj_backend: cxstore.ObjectBackend(&RemoteObjectBackend{
			transport: ObjWireTransport(&Sl188Loopback{
				daemon: daemon
			})
		})
	}
	id := store_register(ms)
	return store_handle_element(id, ms)
}

fn test_188_profile_wire_reads_and_append_on_a_laned_journal() {
	root := sl188_root('prof')
	local, jl := sl188_laned_mount(root)
	t := sl188_truth(jl, false)
	jx := sl188_attach(sl188_profile_client(local, 'pw'))
	sl188_reads('profile', jx, t)
	sl188_verify('profile', jx)
	sl188_append('profile', jx, jl, t)
	// a second client's reads after the append: the same rows hold
	jx2 := sl188_attach(sl188_profile_client(local, 'pw2'))
	t2 := sl188_truth(jl, true)
	sl188_reads('profile, second client', jx2, t2)
	sl188_verify('profile, second client', jx2)
	sl188_plain('profile', jx2, jl)
	os.rmdir_all(root) or {}
}

// ── the XSP store profile (a real listener and the real client session) ──

fn sl188_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	a := l.addr() or { return 0 }
	p := int(a.port() or { 0 })
	l.close() or {}
	return p
}

fn sl188_never() bool {
	return false
}

fn sl188_serve(local cx.Node) string {
	me := svc_mint_xsp_principal() or { panic(err) }
	port := sl188_free_port()
	assert port != 0, 'no free port'
	listener := svc_listen('tcp://127.0.0.1:${port}')
	assert !svc_is_err(listener), 'listen: ${svc_err_text(listener)}'
	cfg := XspConfig{
		enabled:       true
		addr:          '127.0.0.1:${port}'
		identity_did:  me.did
		identity_seed: hex.decode(me.seed_hex) or { panic(err) }
	}
	ctx := ServeContext{
		mounts:   {
			'main': local
		}
		xsp_addr: cfg.addr
		xsp_did:  me.did
		xsp_cfg:  cfg
	}
	mut srv := new_store_xsp_server(cfg, ctx)
	spawn store_xsp_liveness_sweeper(mut srv)
	spawn store_xsp_accept_loop(mut srv, listener, sl188_never)
	return 'cx-store+xsp://127.0.0.1:${port}/'
}

fn sl188_xsp_client(url string) cx.Node {
	caps_set_all()
	seed := []u8{len: 32, init: 0x88}
	did := code.did_key_from_seed(seed) or { panic('did: ${err}') }
	os.setenv('CX_SL188_SEED', seed.hex(), true)
	idopts := cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(did)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_SL188_SEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string(url), idopts]) or {
		panic('xsp open: ${err}')
	}
	assert !is_err_value(hx), 'xsp open: ${render_canonical(hx)}'
	return hx
}

fn test_188_xsp_wire_reads_and_append_on_a_laned_journal() {
	root := sl188_root('xsp')
	local, jl := sl188_laned_mount(root)
	t := sl188_truth(jl, false)
	url := sl188_serve(local)
	jx := sl188_attach(sl188_xsp_client(url))
	sl188_reads('xsp', jx, t)
	sl188_verify('xsp', jx)
	sl188_append('xsp', jx, jl, t)
	jx2 := sl188_attach(sl188_xsp_client(url))
	t2 := sl188_truth(jl, true)
	sl188_reads('xsp, second client', jx2, t2)
	sl188_verify('xsp, second client', jx2)
	sl188_plain('xsp', jx2, jl)
	os.rmdir_all(root) or {}
}

// a store written by a journal that then closed, served from a fresh mount: nothing but the
// store's own log names the lane (no mark of any build)
fn test_188_xsp_a_store_written_and_closed_then_served() {
	caps_set_all()
	root := sl188_root('closed')
	jw := sl188_call('journal-open', [cx.mk_string('file://${root}/served'), cx.mk_string(sl188_tenant)])
	assert !is_err_value(jw), render_canonical(jw)
	r := sl188_call('journal-append-all', [jw, store_seq([sl188_ev('a1'), sl188_ev('a2'),
		sl188_ev('a3')]), sl188_at()])
	assert !is_err_value(r), 'append-all: ${render_canonical(r)}'
	sl188_call('journal-close', [jw])
	local := sl188_mount(root)
	url := sl188_serve(local)
	jx := sl188_attach(sl188_xsp_client(url))
	h := sl188_call('journal-head-fresh', [jx, cx.mk_string(sl188_stream)])
	assert sl188_err_code(h) == sl188_code || (h.is_element() && jrn_entry_attr(h.element(), 'seq') == '3'), 'cx-platform-store#188 (xsp, written then served): head-fresh answers seq 3 or ${sl188_code}: ${render_canonical(h)}'
	s := sl188_call('journal-since', [jx, cx.mk_int(1), cx.mk_string(sl188_stream)])
	assert sl188_err_code(s) == sl188_code || render_canonical(s).contains('id=a3'), 'since: ${render_canonical(s)}'
	a := sl188_call('journal-append', [jx, sl188_ev('b1'), sl188_at()])
	assert sl188_err_code(a) == sl188_code || jrn_entry_attr(a.element(), 'seq') == '4', 'cx-platform-store#188 (xsp, written then served): the append refuses or takes seq 4: ${render_canonical(a)}'
	jl := sl188_attach(local)
	assert sl188_head_seq(jl, sl188_stream) == if sl188_err_code(a) == '' { '4' } else { '3' }, 'the file:// head after'
	os.rmdir_all(root) or {}
}

// a stream the client has read takes the lane after it attached (the daemon's own local
// writer): the client's next operation refuses
fn test_188_xsp_a_stream_that_takes_the_lane_after_the_client_attached() {
	root := sl188_root('late')
	local := sl188_mount(root)
	url := sl188_serve(local)
	jx := sl188_attach(sl188_xsp_client(url))
	r := sl188_call('journal-append', [jx, sl188_ev('w1'), sl188_at_s('late')])
	assert !is_err_value(r), 'the client appends seq 1 over the wire: ${render_canonical(r)}'
	assert sl188_head_seq(jx, 'late') == '1', 'the client reads its head'
	// the documents form, or (a daemon on store-journal-served, #175 step 2) the lane
	assert sl188_laned_seq(local, 'late') in [0, 1], 'the wire append took the documents form or the lane'
	jl := sl188_attach(local)
	rl := sl188_call('journal-append', [jl, sl188_ev('l2'), sl188_at_s('late')])
	assert !is_err_value(rl), 'the daemon-side append: ${render_canonical(rl)}'
	assert sl188_laned_seq(local, 'late') == 2, 'precondition: the daemon-side append took the lane (seq 2)'
	h := sl188_call('journal-head-fresh', [jx, cx.mk_string('late')])
	assert sl188_err_code(h) == sl188_code || jrn_entry_attr(h.element(), 'seq') == '2', 'cx-platform-store#188 (xsp, laned after attach): head-fresh answers seq 2 or ${sl188_code}: ${render_canonical(h)}'
	r1 := sl188_call('journal-read', [jx, cx.mk_int(1), cx.mk_string('late')])
	assert sl188_err_code(r1) == sl188_code || render_canonical(r1).contains('id=w1'), 'cx-platform-store#188 (xsp, laned after attach): a read of seq 1, under the head the client holds, answers the entry or ${sl188_code} — never (): ${render_canonical(r1)}'
	s := sl188_call('journal-since', [jx, cx.mk_int(1), cx.mk_string('late')])
	assert sl188_err_code(s) == sl188_code || render_canonical(s).contains('id=l2'), 'since: ${render_canonical(s)}'
	a := sl188_call('journal-append', [jx, sl188_ev('w3'), sl188_at_s('late')])
	assert sl188_err_code(a) == sl188_code || jrn_entry_attr(a.element(), 'seq') == '3', 'cx-platform-store#188 (xsp, laned after attach): the append refuses or takes seq 3, never a second seq 2: ${render_canonical(a)}'
	assert sl188_head_seq(jl, 'late') == if sl188_err_code(a) == '' { '3' } else { '2' }, 'the file:// head after'
	os.rmdir_all(root) or {}
}

// DESIGN-188 rule 2: on a store with no laned entries, the exchanges of one append and of the
// reads on the store wire, printed for the base and the fix to be compared
fn test_188_exchanges_on_a_store_with_no_laned_entries() {
	root := sl188_root('ex')
	local := sl188_mount(root)
	url := sl188_serve(local)
	jx := sl188_attach(sl188_xsp_client(url))
	jp := sl188_attach(sl188_profile_client(local, 'ex'))
	sl188_call('journal-append', [jx, sl188_ev('warm-x'), sl188_at_s('xs')])
	sl188_call('journal-append', [jp, sl188_ev('warm-p'), sl188_at_s('ps')])
	store_counting = true // the XSP client counts its exchanges only while it is on
	defer {
		store_counting = false
	}
	mut xs := []string{}
	mut ps := []string{}
	for verb in ['journal-append', 'journal-head-fresh', 'journal-read', 'journal-since',
		'journal-verify', 'journal-read-absent'] {
		x0 := xcl_exchanges
		sl188_ex_op(verb, jx, 'xs')
		xs << '${verb}=${xcl_exchanges - x0}'
		p0 := g_sl188_sends
		sl188_ex_op(verb, jp, 'ps')
		ps << '${verb}=${g_sl188_sends - p0}'
	}
	println('X188 EXCHANGES xsp ${xs.join(' ')}')
	println('X188 EXCHANGES profile ${ps.join(' ')}')
	os.rmdir_all(root) or {}
}

fn sl188_ex_op(verb string, j cx.Node, stream string) {
	s := cx.mk_string(stream)
	r := match verb {
		'journal-append' { sl188_call(verb, [j, sl188_ev('e-${stream}'), sl188_at_s(stream)]) }
		'journal-head-fresh' { sl188_call(verb, [j, s]) }
		'journal-read' { sl188_call(verb, [j, cx.mk_int(1), s]) }
		'journal-since' { sl188_call(verb, [j, cx.mk_int(1), s]) }
		'journal-verify' { sl188_call(verb, [j, cx.mk_map([cx.mk_entry('stream', s)])]) }
		else { sl188_call('journal-read', [j, cx.mk_int(99), s]) }
	}
	assert !is_err_value(r), '${verb} on a store with no laned entries: ${render_canonical(r)}'
}

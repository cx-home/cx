module store

import code { caps_set_all, render_canonical }
import cx
import cxstore
import encoding.hex
import rand
import sync

// store_vis_bind_test.v — store.md §6.7 slice 2 (cx-private#1939): a
// store-wire session is bound to ONE class of its mount's lattice at attach
// (its grant's vis=, else the bottom class) and every read is served at that
// class or refused — never the true corpus. Driven through the REAL verb
// dispatch (sx_dispatch_verb_locked) on an established connection.

const vb_lattice = 'public=public staff=public+staff top=public+staff+secret'

fn vb_open() cx.Node {
	caps_set_all()
	h := store_open_impl('mem://vis-bind-${vb_seq()}', '', '', false, true,
		map[string]string{})
	if e := vis_apply(h, vb_lattice, '') {
		panic('lattice: ${e}')
	}
	return h
}

fn vb_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or { panic('put') }
	assert r.is_scalar_node(), 'put answered ${r}'
	return cx.scalar_value_str_public(r.scalar_node().value)
}

fn vb_server(h cx.Node, grants []XspGrant) &StoreXspServer {
	return &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{
			grants: grants
		}
		ctx: ServeContext{
			mounts: {
				'main': h
			}
		}
	}
}

fn vb_conn(mut srv StoreXspServer, principal string) int {
	cls := vis_bind_class(srv.cfg.grants, principal, srv.ctx.mounts['main'] or { panic('mount') }) or {
		panic('bind: ${err.msg()}')
	}
	srv.next_conn++
	id := srv.next_conn
	srv.conns[id] = &SxConn{
		id:          id
		out:         chan &SxOutFrame{cap: 1024}
		open:        true
		established: true
		principal:   principal
		mount:       'main'
		vis_class:   cls
	}
	return id
}

fn vb_call(mut srv StoreXspServer, conn int, req_text string) string {
	doc := cx.parse(req_text) or { panic('req parse: ${err.msg()}') }
	mut c := srv.conns[conn] or { panic('conn') }
	sx_dispatch_verb_locked(mut srv, mut c, 1, doc.elements[0].element())
	mut outp := ''
	for {
		mut b := []u8{}
		if !sx_out_try_pop(c, mut b) {
			break
		}
		outp += b.bytestr() + '\n'
	}
	return outp
}

const vb_grants = [
	XspGrant{
		did:  'did:key:staff'
		caps: ['read']
		vis:  'staff'
	},
	XspGrant{
		did:  'did:key:top'
		caps: ['read']
		vis:  'top'
	},
]

fn test_binding_unbound_is_bottom_and_grant_names_the_class() {
	h := vb_open()
	assert vis_bind_class(vb_grants, 'did:key:nobody', h)! == 'public'
	assert vis_bind_class(vb_grants, 'floor:anon', h)! == 'public'
	assert vis_bind_class(vb_grants, 'did:key:staff', h)! == 'staff'
	assert vis_bind_class(vb_grants, 'did:key:top', h)! == 'top'
	two := [vb_grants[0], XspGrant{
		did:  'did:key:staff'
		caps: ['write']
		vis:  'top'
	}]
	if _ := vis_bind_class(two, 'did:key:staff', h) {
		assert false, 'two classes for one principal must refuse the binding'
	}
	plain := store_open_impl('mem://vis-bind-plain', '', '', false, true, map[string]string{})
	assert vis_bind_class(vb_grants, 'did:key:nobody', plain)! == ''
	if _ := vis_bind_class(vb_grants, 'did:key:staff', plain) {
		assert false, 'a class bound on a mount with no lattice must refuse'
	}
}

fn test_get_serves_the_class_corpus_only() {
	h := vb_open()
	clear := vb_put(h, '[note [title hello]]')
	mixed := vb_put(h, '[memo [title q3] [pay cx:vis=secret [amount 914]] [plan cx:vis=staff [step one]]]')
	mut srv := vb_server(h, vb_grants)
	pubc := vb_conn(mut srv, 'did:key:nobody')
	staff := vb_conn(mut srv, 'did:key:staff')
	top := vb_conn(mut srv, 'did:key:top')
	// nothing concealed: the true hash IS the class address
	assert vb_call(mut srv, pubc, '[get hash="${clear}"]').contains('present=true')
	// concealed below the class: the true hash answers exactly as an absent one
	r := vb_call(mut srv, pubc, '[get hash="${mixed}"]')
	assert r.contains('present=false'), 'a true hash below the class leaked: ${r}'
	assert !r.contains('914')
	// the top class reads the true corpus
	t := vb_call(mut srv, top, '[get hash="${mixed}"]')
	assert t.contains('present=true'), t
	// a class above the binding refuses CXER1149
	up := vb_call(mut srv, staff, '[get hash="${mixed}" class=top]')
	assert up.contains('CXER1149') && up.contains('above this session'), up
	// an undeclared class refuses CXER1148
	assert vb_call(mut srv, staff, '[get hash="${mixed}" class=nope]').contains('CXER1148')
}

fn test_query_walks_the_class_projection_and_its_addresses_resolve() {
	h := vb_open()
	vb_put(h, '[memo [title q3] [pay cx:vis=secret [amount 914]] [plan cx:vis=staff [step one]]]')
	mut srv := vb_server(h, vb_grants)
	pubc := vb_conn(mut srv, 'did:key:nobody')
	staff := vb_conn(mut srv, 'did:key:staff')
	qp := vb_call(mut srv, pubc, '[query path="//memo"]')
	assert qp.contains('cx:redacted'), 'the public view carries markers: ${qp}'
	assert !qp.contains('914') && !qp.contains('step'), 'public saw a concealed element: ${qp}'
	qs := vb_call(mut srv, staff, '[query path="//memo"]')
	assert qs.contains('step') && !qs.contains('914'), 'staff view: ${qs}'
	// the class address the query served resolves for get at that class
	addr := vb_addr(qp)
	assert addr != '', 'the public query names no class address: ${qp}'
	g := vb_call(mut srv, pubc, '[get hash="${addr}"]')
	assert g.contains('present=true'), 'served class address ${addr}: ${g}'
	// ... and only at that class
	assert vb_call(mut srv, staff, '[get hash="${addr}"]').contains('present=false')
	// a session may ask a LOWER class than its binding
	ql := vb_call(mut srv, staff, '[query path="//memo" class=public]')
	assert !ql.contains('step'), 'staff asking public got staff content: ${ql}'
}

fn test_journal_and_unported_reads_refuse_below_the_top() {
	h := vb_open()
	vb_put(h, '[memo [pay cx:vis=secret [amount 914]]]')
	mut srv := vb_server(h, vb_grants)
	pubc := vb_conn(mut srv, 'did:key:nobody')
	top := vb_conn(mut srv, 'did:key:top')
	j := vb_call(mut srv, pubc, '[journal-read]')
	assert j.contains('CXER1149') && j.contains('top-class only'), j
	assert vb_call(mut srv, pubc, '[query-fold]').contains('CXER1149')
	assert vb_call(mut srv, pubc, '[feed]').contains('CXER1149')
	// a top-class session is not gated
	assert !vb_call(mut srv, top, '[list]').contains('CXER1149')
	// writes go to the true corpus at any class
	assert !vb_call(mut srv, pubc, '[capabilities]').contains('CXER1149')
}

fn test_config_binds_only_declared_classes() {
	base := '[cxstore-service [bind addr="127.0.0.1:9000"] [stores [store name=main url="mem://m" visibility="${vb_lattice}"]] [xsp [grants [grant did="did:key:a" caps="read" vis=%V%]]]]'
	cfg := parse_service_config(base.replace('%V%', 'staff')) or {
		panic('a declared class must load: ${err.msg()}')
	}
	assert cfg.stores[0].visibility == vb_lattice
	assert cfg.xsp.grants[0].vis == 'staff'
	if _ := parse_service_config(base.replace('%V%', 'board')) {
		assert false, 'an undeclared class must refuse the load'
	}
	nolat := '[cxstore-service [bind addr="127.0.0.1:9000"] [stores [store name=main url="mem://m"]] [xsp [grants [grant did="did:key:a" caps="read" vis=staff]]]]'
	if _ := parse_service_config(nolat) {
		assert false, 'vis= with no lattice anywhere must refuse the load'
	}
}

fn vb_seq() string {
	return rand.ulid().to_lower()
}

// vb_addr answers the first result's document address (`doc='…'`) in `frames`.
fn vb_addr(frames string) string {
	return frames.find_between("doc='", "'")
}

fn test_list_iter_aliases_name_class_addresses_only() {
	h := vb_open()
	clear := vb_put(h, '[note [title hello]]')
	mixed := vb_put(h, '[memo [title q3] [pay cx:vis=secret [amount 914]]]')
	store_stdlib_builtin_inner('store-set-alias', [h, store_str('latest'), store_str(mixed)]) or {
		panic('alias')
	}
	mut srv := vb_server(h, vb_grants)
	pubc := vb_conn(mut srv, 'did:key:nobody')
	top := vb_conn(mut srv, 'did:key:top')
	l := vb_call(mut srv, pubc, '[list]')
	assert l.contains(clear), 'an unconcealing doc keeps its address: ${l}'
	assert !l.contains(mixed), 'a true hash below the class was listed: ${l}'
	assert l.count('[hash ') == 2, 'every doc has a class view: ${l}'
	assert vb_call(mut srv, top, '[list]').contains(mixed)
	it := vb_call(mut srv, pubc, '[iter]')
	assert !it.contains(mixed) && !it.contains('914'), 'iter leaked: ${it}'
	a := vb_call(mut srv, pubc, '[aliases [k name=latest]]')
	assert a.contains('present=true') && !a.contains(mixed), 'alias leaked its true target: ${a}'
	// the alias's class address resolves through get at that class
	addr := a.find_between('hash="', '"')
	assert vb_call(mut srv, pubc, '[get hash="${addr}"]').contains('present=true')
	assert vb_call(mut srv, top, '[aliases [k name=latest]]').contains(mixed)
}

fn test_hash_links_are_rewritten_in_class() {
	h := vb_open()
	a := vb_put(h, '[memo [title q3] [pay cx:vis=secret [amount 914]]]')
	b := vb_put(h, '[index [entry to="${a}"] [plain to="sha2-256:${'1'.repeat(64)}"]]')
	mut srv := vb_server(h, vb_grants)
	pubc := vb_conn(mut srv, 'did:key:nobody')
	top := vb_conn(mut srv, 'did:key:top')
	// B conceals nothing itself, but names A's true hash: its public view
	// differs from it, so B's true hash is not a public address either
	assert vb_call(mut srv, pubc, '[get hash="${b}"]').contains('present=false')
	q := vb_call(mut srv, pubc, '[query path="//index"]')
	assert !q.contains(a), 'a true hash below the class survived in a link: ${q}'
	assert q.contains('1'.repeat(64)), 'an address of no stored doc is left as it is: ${q}'
	// the rewritten link resolves, at the class, to A's class view
	ia := q.find_between('[entry to=', ']').trim('"\' ')
	assert ia.starts_with('sha2-256:') && ia != a, 'link: ${ia}'
	g := vb_call(mut srv, pubc, '[get hash="${ia}"]')
	assert g.contains('present=true'), 'the in-class link must resolve: ${g}'
	// the class corpus verifies closed
	v := store_stdlib_builtin_inner('store-verify', [h, vb_class_opt('public')]) or { panic('verify') }
	assert render_canonical(v).contains('valid=true'), render_canonical(v)
	// the top class reads the true link
	assert vb_call(mut srv, top, '[query path="//index"]').contains(a)
}

fn vb_class_opt(cls string) cx.Node {
	e := cx.mk_element(cx.Element{
		name:  'map'
		attrs: [cx.Attribute{
			name:  'class'
			value: cx.sv_of(cls)
		}]
	})
	return e
}

// VbWireGetter resolves objects through `objects-get` on a bound session —
// the peer side of a class-C fetch.
struct VbWireGetter {
	srv  &StoreXspServer
	conn int
}

fn (g VbWireGetter) get(h []u8) ?[]u8 {
	mh := cx.cx_multihash_encode('sha2-256', h) or { return none }
	mut srv := unsafe { g.srv }
	r := vb_call(mut srv, g.conn, '[objects-get [o h::bytes=0x${mh.hex()}]]')
	if !r.contains('[bytes::bytes 0x') {
		return none
	}
	return hex.decode(r.find_between('[bytes::bytes 0x', ']').trim_space()) or { return none }
}

// vb_addrs answers every `sha2-256:<64 hex>` address in `text`, in order.
fn vb_addrs(text string) []string {
	mut out := []string{}
	mut i := 0
	for {
		j := text.index_after('sha2-256:', i) or { break }
		a := text[j..j + 9 + 64]
		if a !in out {
			out << a
		}
		i = j + 9
	}
	return out
}

fn test_class_peer_sync_is_a_closed_class_corpus() {
	h := vb_open()
	a := vb_put(h, '[memo [title q3] [pay cx:vis=secret [amount 914]]]')
	b := vb_put(h, '[index [entry to="${a}"]]')
	clear := vb_put(h, '[note [title hello]]')
	mut srv := vb_server(h, vb_grants)
	pubc := vb_conn(mut srv, 'did:key:nobody')
	// the peer: list at the class, then refs + objects for each address
	keys := vb_addrs(vb_call(mut srv, pubc, '[list]'))
	assert keys.len == 3, 'list: ${keys}'
	assert a !in keys && b !in keys && clear in keys, 'list named a true hash below the class: ${keys}'
	rep := store_open_impl('mem://vis-rep-${vb_seq()}', '', '', false, true, map[string]string{})
	mut rms := store_for_guard(rep) or { panic('replica') }
	getter := VbWireGetter{
		srv:  srv
		conn: pubc
	}
	for k in keys {
		r := vb_call(mut srv, pubc, '[refs [k key="${k}"]]')
		assert r.contains('present=true'), 'refs at the class: ${r}'
		mh := hex.decode(r.find_between('root::bytes=0x', ']').trim_space()) or { panic('mh') }
		root := mh[2..].clone() // sha2-256 multihash: 0x12 0x20 + digest
		live := cxstore.mark_live(getter, [root])
		assert live.len > 0, 'no object served for ${k}'
		for _, p in live {
			rms.obj_sink.put(p)
		}
		store_root_put(mut rms, k, root, false, true)
	}
	// the replica is a closed, hash-consistent corpus with no true hash below
	// the class and no concealed content
	v := render_canonical(store_stdlib_builtin_inner('store-verify', [rep]) or { panic('verify') })
	assert v.contains('valid=true') && v.contains('docs=3'), v
	for k in keys {
		t := render_canonical(store_stdlib_builtin_inner('store-get-doc', [rep, store_str(k)]) or {
			panic('get')
		})
		assert !t.contains(a) && !t.contains(b) && !t.contains('914'), 'replica doc ${k}: ${t}'
	}
	// the true object graph is no oracle below the class
	ms := store_for_guard(h) or { panic('ms') }
	tr := store_root(ms, a) or { panic('root') }
	tmh := cx.cx_multihash_encode('sha2-256', tr) or { panic('mh') }
	assert vb_call(mut srv, pubc, '[objects-have [o h::bytes=0x${tmh.hex()}]]').contains(tmh.hex()), 'a true root must read missing'
	assert !vb_call(mut srv, pubc, '[objects-get [o h::bytes=0x${tmh.hex()}]]').contains('[bytes::bytes')
	assert vb_call(mut srv, pubc, '[refs [k key="${a}"]]').contains('present=false')
	// the per-epoch history answers by class address (ref@class)
	lg := vb_call(mut srv, pubc, '[log]')
	// the reply payload parses as CX text (a [ref …] would not: E207)
	lr := lg[lg.index('[log-result') or { 0 }..].trim_space()
	cx.parse(lr) or { panic('the log reply does not parse: ${err.msg()}: ${lr}') }
	assert lg.contains('[advance ') && !lg.contains(a) && !lg.contains(b), 'log at the class: ${lg}'
	for k in keys {
		assert lg.contains(k), 'the class log names ${k}: ${lg}'
	}
	// the top class reads the true per-epoch history
	topc := vb_conn(mut srv, 'did:key:top')
	tl := vb_call(mut srv, topc, '[log]')
	assert tl.contains('[advance ') && tl.contains(a) && tl.contains(b), 'the top log: ${tl}'
	// an erase drops the class objects: the erased doc's class view is gone
	mut ems := store_for_guard(h) or { panic('ms') }
	tomb := store_erase_tombstone(a, tr, '2026-10-15T12:00:00Z', 'did:key:tester', 'gdpr-17',
		'shred-1939')
	assert store_erase_doc_local(mut ems, a, tomb)
	mut pa := []string{}
	for k in keys {
		if k != clear && !vb_call(mut srv, pubc, '[get hash="${k}"]').contains('present=true') {
			pa << k
		}
	}
	assert pa.len == 1, 'the erased doc\'s class address must stop resolving: ${pa}'
	ra := vb_call(mut srv, pubc, '[refs [k key="${pa[0]}"]]')
	assert ra.contains('present=false'), ra
}

fn test_journal_aliases_refuse_below_the_top() {
	h := vb_open()
	a := vb_put(h, '[entry [do one]]')
	store_stdlib_builtin_inner('store-set-alias', [h, store_str('cx-journal/head/acme'), store_str(a)]) or {
		panic('alias')
	}
	store_stdlib_builtin_inner('store-set-alias', [h, store_str('latest'), store_str(a)]) or {
		panic('alias')
	}
	mut srv := vb_server(h, vb_grants)
	pubc := vb_conn(mut srv, 'did:key:nobody')
	top := vb_conn(mut srv, 'did:key:top')
	r := vb_call(mut srv, pubc, '[aliases [k name="cx-journal/head/acme"]]')
	assert r.contains('CXER1149') && r.contains('top-class only'), r
	all := vb_call(mut srv, pubc, '[aliases all=true]')
	assert all.contains('latest') && !all.contains('cx-journal/'), all
	assert !vb_call(mut srv, pubc, '[log]').contains('cx-journal/')
	assert vb_call(mut srv, top, '[aliases [k name="cx-journal/head/acme"]]').contains('present=true')
}

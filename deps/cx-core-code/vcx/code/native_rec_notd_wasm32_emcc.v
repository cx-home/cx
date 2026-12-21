@[has_globals]
module code

import cx
import os
import strings
import hash.fnv1a

// ── unit records (cx-private#2068) ────────────────────────────────────────────
//
// A `cx build --native` executable (OUT) found the function the training run
// linked for a def by generating the def's C source at its first call, only to
// hash it into the table key (native_aot_find) and to collect the call's
// metadata: the answer's shape, the free names, the host call sites. For
// n-body that generation was about 0.7 MB of the eval thread's start-up
// allocation, past the collector's first flush (https://github.com/cx-home/v/issues/76).
//
// The training run now writes, beside each unit it emits, a RECORD of that
// metadata (emit/recs.txt, one line per unit; `cx build` puts it in the table
// object as cxn_aot_recs). OUT reads the record for a call whose identity it
// matches — the def (its text hash, or for a nameless body its spans), its
// arity, the argument shapes, the noted answer it generates with, and whether
// a capture or a hosting frame is in play — and links the key's function
// without generating anything. A record is written only when everything in the
// metadata names something OUT resolves by name or by value: a host site's
// scope is the call's own defining scope, nil, or a module scope by its key
// (module_scope_key, a digest of the module's source); a site the compiled tree
// runs (a literal, a path) leaves the unit with no record, and OUT generates
// it as before. A 'cn' site — a node of the unit's own compiled tree — is
// named by its place in the tree (cn_rec_walk), and a [par] map site by count
// (cx-core-code#268). A record whose key the table
// does not hold, or whose scope does not resolve, is not taken either.

__global (
	// g_native_recs: the records the training run wrote (identity -> record)
	g_native_recs map[string]string
	// g_native_rec_in: the image's records (cxn_aot_recs), read once
	g_native_rec_in   map[string]string
	g_native_rec_read bool
)

fn C.cxn_aot_recs() &char

// CX_NATIVE_RECS=0: OUT takes no record and generates every unit as before
// records (the generator stays the path for a unit with no record; the tests
// that pin its behaviour in OUT — seeds, siblings — run under it)
const native_recs_on = os.getenv('CX_NATIVE_RECS') != '0'

// NRec is a unit's record read back: the table key and the metadata
// native_gen would have answered.
struct NRec {
	key    u64
	res    &NTy = unsafe { nil }
	frees  []NFree
	hnames []string
	hosts  []NHost
	// npsites: the unit's [par] map sites (ctx->parw's ids), by count — a site
	// holds the generator's state at the map, which no record can name, so OUT
	// takes the record with that many lazy sites and generates the unit again
	// only at a site's first ask above the bound (native_par_lazy_fill,
	// cx-core-code#268)
	npsites int
	// clazy: the 'cn' sites of an inlined callee's node (host site indexes),
	// written with no node named — OUT fills each at its first ask from the
	// unit generated again (native_cn_lazy_fill, cx-core-code#268)
	clazy []int
	// gf: the switches the training run's generation answered under (G<n>;,
	// g_native_gen_okf), for a lazy site's fill (native_lazy_gen)
	gf int
	// wk, wptr: each [par] site's worker key and answer kind (W<i>,<key>,
	// <ptr>; written once the training run built a worker that makes no host
	// call), 0 / false for a site the record names no worker for
	// (native_par_worker links it, cx-core-code#268)
	wk   []u64
	wptr []bool
	// wopq: the site's answers are opaque values (Q; after its W entry,
	// https://github.com/cx-home/cx-private/issues/2119)
	wopq []bool
	// wh: each such worker's host sites (Y<n>; after its W entry, in the H
	// block's form, named against the unit's scope), none when it makes no
	// host call
	wh [][]NHost
	// refused: the training run's generation refused this call's identity for
	// good (native_rec_refused_line) — OUT declines the def at once, nothing
	// generated (cx-core-code#268)
	refused bool
}

// native_rec_refused_line is the record of a call whose generation the
// training run refused for good (the def's state set 3, no function linked
// for it): OUT generated that unit again at the call, up to the same refusal
// — reverse-complement's letters/4 ('refused at if_'), its C source built and
// dropped at every start. One identity generates one unit (native_rec_id), so
// the refusal is the identity's; OUT reads it and declines the def without
// generating (native_unit_of). CX_NATIVE_REFREC=0 writes and takes none — the
// A/B arm.
const native_rec_refused_line = 'X'

const native_refrec_on = os.getenv('CX_NATIVE_REFREC') != '0'

// native_parrec_on: a unit with [par] map sites has a record (P<n>; its sites
// filled at their first ask, cx-core-code#268); CX_NATIVE_PARREC=0 writes
// none for it, as before — the A/B arm
const native_parrec_on = os.getenv('CX_NATIVE_PARREC') != '0'

// native_parwrec_on: OUT links a lazy [par] site's worker by the key its
// record names (W<i>,<key>,<ptr>;); CX_NATIVE_PARWREC=0 fills the site from
// the unit generated again instead, as before — the A/B arm (cx-core-code#268)
const native_parwrec_on = os.getenv('CX_NATIVE_PARWREC') != '0'

fn rec_counted(mut s strings.Builder, v string) {
	s.write_string('${v.len}:')
	s.write_string(v)
}

// native_rec_head answers the head of a def's identity: its text hash, or a
// nameless body's (a program's top-level form, a [?fn] literal) node spans;
// none when it has neither
fn native_rec_head(cd &CompiledDef) ?string {
	if cd.shash != 0 {
		return 'h${cd.shash:016x}'
	}
	if cd.spans.len < 2 {
		return none // no position to name it by
	}
	mut sp := strings.new_builder(cd.spans.len * 12)
	for c in cd.spans {
		sp.write_string('${c.line},${c.col},${c.file},${c.foreign};')
	}
	return 's${fnv1a.sum64_string(sp.str()):016x}'
}

// native_seed_key answers the key the image's seeds file a def's noted answer
// under: a named def's name and arity; an anonymous def's ([?fn], not a
// top-level form) identity head and arity, '#' first so no name can be it
// (cx-core-code#268: the training run signed k-nucleotide's predicates with
// the answer their compiled runs noted, the executable met them with none, and
// their records' identities never matched); none for any other
fn native_seed_key(cd &CompiledDef) ?string {
	if cd.sname != '' {
		return '${cd.sname}/${cd.nparam}'
	}
	if cd.top {
		return none
	}
	return '#${native_rec_head(cd)?}/${cd.nparam}'
}

// native_rec_id answers the identity a unit's record is filed under: the
// def (its text hash; a nameless body — a program's top-level form, a [?fn]
// literal — by its node spans), its arity and slot count, the argument shapes,
// the noted answer, and the capture and hosting frame in play. Two calls with
// one identity generate the same unit.
fn native_rec_id(cd &CompiledDef, cap &map[string]cx.Node, host &MatchEnv, sig []&NTy) ?string {
	mut s := strings.new_builder(128)
	s.write_string(native_rec_head(cd)?)
	s.write_string('/${cd.nparam}/${cd.nslots}/${cd.top}/')
	for t in sig {
		s.write_string(native_ty_seed(t))
		s.write_string(',')
	}
	s.write_string('/')
	if isnil(cd.native.rhint) {
		s.write_string('-')
	} else {
		s.write_string(native_ty_seed(cd.native.rhint))
	}
	s.write_string('/')
	if !isnil(cap) && cap.len > 0 {
		mut ks := cap.keys()
		ks.sort()
		for k in ks {
			rec_counted(mut s, k)
		}
	}
	s.write_string(if isnil(host) { '/-' } else { '/H' })
	return s.str()
}

// native_ty_plain: the shape carries nothing its seed leaves out (NTy.num,
// atom, bconst), so the seed reads back as the very shape
fn native_ty_plain(t &NTy) bool {
	if isnil(t) {
		return true
	}
	if t.num || t.atom != '' || t.bconst != 0 {
		return false
	}
	for ft in t.fts {
		if !native_ty_plain(ft) {
			return false
		}
	}
	return native_ty_plain(t.elem)
}

fn rec_ty(mut s strings.Builder, t &NTy) bool {
	if isnil(t) {
		s.write_string('0:')
		return true
	}
	if t.num && t.atom == '' && t.bconst == 0 {
		// an opaque number (nty_num: a bigint operator's answer, a [cast N
		// :bigint]) — '#' before its seed, which leaves NTy.num out
		// (https://github.com/cx-home/cx-private/issues/2052: pi-digits'
		// top-level form had no record for want of it)
		mut c := NTy{
			...*t
			num: false
		}
		if !native_ty_plain(&c) {
			return false
		}
		s.write_string('#')
		rec_counted(mut s, native_ty_seed(&c))
		return true
	}
	if !native_ty_plain(t) {
		return false
	}
	rec_counted(mut s, native_ty_seed(t))
	return true
}

// rec_flags writes a host site's operand flags: its owned operands (own), the
// texts it drops (drop) and keep / kskip / perr / kleave — a unit linked from
// its record runs its sites as the generated one does (the owned limb lane,
// cx-private#2052)
fn rec_flags(mut s strings.Builder, h NHost) {
	s.write_string('o${h.own.len};')
	for b in h.own {
		s.write_string(if b { '1' } else { '0' })
	}
	s.write_string('d${h.drop.len};')
	for d in h.drop {
		s.write_string('${d};')
	}
	for b in [h.keep, h.kskip, h.perr, h.kleave, h.nores] {
		s.write_string(if b { '1' } else { '0' })
	}
}

// rec_items writes a 'seq' / 'arr' site's item kinds and, per item, what the
// host call reads of its node (native_host_call: an absent item counts only as
// a sequence literal's; a bare word item answers its string): 'L' a sequence
// literal, 'B<name>' a bare word (a call with no arguments, not explicit),
// 'O' anything else
fn rec_items(mut s strings.Builder, h NHost) {
	s.write_string('k${h.skinds.len};')
	for k in h.skinds {
		rec_counted(mut s, k)
	}
	s.write_string('a${h.kast.len};')
	for a in h.kast {
		if a is cx.ProgramLiteral && a.kind == .sequence_lit {
			s.write_string('L')
		} else if a is cx.ProgramCall && !a.explicit_call() && a.args().len == 0 {
			s.write_string('B')
			rec_counted(mut s, a.name)
		} else {
			s.write_string('O')
		}
	}
}

// rec_steps_plain answers whether a 'path' site's steps are each a plain named
// step — an axis and a name the program wrote: no computed name (`$m.$k`), no
// resolved name kind, no kind test, no predicate — which is all a record
// writes of a step (rec_steps); a site with any other step has no record
fn rec_steps_plain(steps []cx.ProgramPathStep) bool {
	if steps.len == 0 {
		return false
	}
	for st in steps {
		if st.name == '' || st.computed_name != '' || st.name_kind != '' || st.kind_test != .none
			|| st.predicates.len > 0 {
			return false
		}
	}
	return true
}

// rec_steps writes a 'path' site's steps: p<n>; then each step's axis (its
// PathStepKind's number) and its name
fn rec_steps(mut s strings.Builder, steps []cx.ProgramPathStep) {
	s.write_string('p${steps.len};')
	for st in steps {
		s.write_string('${int(st.kind)};')
		rec_counted(mut s, st.name)
	}
}

// rec_knode writes a 'const' / 'cast' site's value: null, or a keyword's text
// (a cast's target); false for any other
fn rec_knode(mut s strings.Builder, k cx.Node) bool {
	if !k.is_scalar_node() {
		return false
	}
	sn := k.scalar_node()
	if sn.data_type == .null_type {
		s.write_string('z')
	} else if sn.data_type == .atom_type && sn.value.is_string() {
		s.write_string('k')
		rec_counted(mut s, sn.value.string_value())
	} else {
		return false
	}
	return true
}

// rec_scope writes a scope a host site or a free name reads: 'N' none, 'D' the
// call's own defining scope, 'M<key>' a module's scope by its key; false for
// any other (a record is then not written)
fn rec_scope(mut s strings.Builder, sc &Scope, ds &Scope, prog &ProgramState) bool {
	if isnil(sc) {
		s.write_string('N')
		return true
	}
	if voidptr(sc) == voidptr(ds) {
		s.write_string('D')
		return true
	}
	if isnil(prog) {
		return false
	}
	mut pm := unsafe { &ProgramState(prog) }
	k := pm.module_scope_key_of(sc) or { return false }
	s.write_string('M')
	rec_counted(mut s, k)
	return true
}

// CnRecWalk walks a def's CN tree in the fixed order a record names a 'cn'
// site's node by (cx-core-code#268): a node, then its kids, a comprehension's
// steps (expr, skip, chunk, a barrier's group key and keys) and yield, and a
// [?fn] value's body. It counts every node (n), answers the ordinal of the
// first visit of TARGET (at), and finds the node at ordinal WANT (found).
struct CnRecWalk {
mut:
	n      int
	at     int = -1
	target voidptr
	want   int = -1
	found  &CN = unsafe { nil }
}

fn (mut w CnRecWalk) walk(n &CN) {
	if isnil(n) {
		return
	}
	if w.at < 0 && !isnil(w.target) && voidptr(n) == w.target {
		w.at = w.n
	}
	if w.n == w.want {
		w.found = unsafe { n }
	}
	w.n++
	for k in n.kids {
		w.walk(k)
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			w.walk(st.expr)
			w.walk(st.skip)
			w.walk(st.chunk)
			if !isnil(st.bar) {
				w.walk(st.bar.gkey)
				for k in st.bar.keys {
					w.walk(k)
				}
			}
		}
		w.walk(n.fr.yield)
	}
	w.walk(n.c.fbody)
}

// rec_cn writes a 'cn' site's node by its place in the unit's own tree — its
// ordinal, kind and name and the tree's size — and the slots and free names
// it reads; false when the site is not a node of UCD's tree (an inlined
// callee's), so no record is written
fn rec_cn(mut s strings.Builder, h NHost, ucd &CompiledDef) bool {
	if isnil(h.cn) || isnil(ucd) || isnil(ucd.root) || voidptr(h.cd) != voidptr(ucd) {
		return false
	}
	mut w := CnRecWalk{
		target: voidptr(h.cn)
	}
	w.walk(ucd.root)
	if w.at < 0 {
		return false
	}
	s.write_string('c${w.at};${int(h.cn.k)};')
	rec_counted(mut s, h.cn.name)
	s.write_string('${w.n};${h.cslots.len};')
	for sl in h.cslots {
		s.write_string('${sl};')
	}
	s.write_string('${h.cfree.len};')
	for nm in h.cfree {
		rec_counted(mut s, nm)
	}
	return true
}

// rec_wjoin answers whether a site with a jname is one a record can name: an
// 'eff' site that is a write of joined chunks written in place (gen_wjoin,
// cx-private#2052) — its jname is native_wjoin_tag and the names of three defs
// of the site's scope, which the host call reads with the site's shapes and
// nothing else (native_wjoin_nodes). A record refused every jname, so a unit
// that holds such a write had none and OUT generated it at its first call:
// cx-examples' reverse-complement at f3b0112 read 8,704 KB idle against
// 4,272 KB for the program before its port (cx-core-code#268).
fn rec_wjoin(h NHost) bool {
	return h.kind == 'eff' && h.jname.starts_with(native_wjoin_tag) && h.jname.count('|') == 3
}

// rec_host writes one host site of a record (native_rec_line's H block; a
// [par] worker's sites, cx-core-code#268): false when it names something OUT
// cannot resolve by name or value
fn rec_host(mut s strings.Builder, h NHost, ds &Scope, prog &ProgramState, ucd &CompiledDef) bool {
	// 'id': a value read back in a shape, its one argument and its answer
	// shape all it holds (a [continue]'s, loop_hoist_ints' int read of an
	// opaque name a [?loop] compares: n-body's top-level form, cx-private#2047)
	// 'cast' / 'olen' / 'opack': a [cast V :T] (its target the knode), a
	// [?loop]'s opaque entry length and its [continue]'s put-back — named
	// by their shapes alone (cx-private#2052: pi-digits' spigot)
	// 'strhole': a [?str] hole over an opaque value; 'seq' / 'arr': a
	// literal of opaque items, its item kinds and each item's reading
	// (rec_items) — the top-level form read with its values held opaque
	// 'emptyyield' / 'absent' / 'narrow': a [?for]'s opaque yield test,
	// eval_else's absence test, a value that may be an err passed on — the
	// argument's shape, the answer's and the flags all they hold
	// (cx-core-code#268: mandelbrot's and regex-redux' top-level forms); a
	// 'narrow' answer's opaque source (NTy.osrc) is left out of a seed, so
	// one naming it has none
	if h.kind == 'narrow' && !isnil(h.rt) && h.rt.osrc != '' {
		return false
	}
	// 'cn': a node of the unit's own compiled tree, by its place in the
	// tree (rec_cn; cx-core-code#268: spectral-norm's main/1, mandelbrot's
	// top-level form)
	// 'fcomp': a comprehension over columnar data, its node of the unit's
	// own tree by its place as a 'cn' site's (rec_cn) — OUT reads its one
	// AST and hole names off that node (cx-core-code#268: k-nucleotide's
	// dna/1); one of another def's tree (an inlined callee's) has none
	if h.kind == 'fcomp' && (isnil(h.cn) || isnil(ucd) || voidptr(h.cd) != voidptr(ucd)
		|| h.kast.len != 1 || h.cslots.len > 0 || h.cn.k != .fcomp) {
		return false
	}
	// 'path': a step of an opaque value (apply_value_path over the one
	// argument) — its steps by kind and name, when each is a plain named
	// step (rec_steps; cx-core-code#268: reverse-complement's top-level form
	// reads `$r.rem` and `$r.pending` of the map its letters def answers)
	if h.kind == 'path' && (h.tys.len != 1 || isnil(h.tys[0]) || h.tys[0].osrc != ''
		|| !rec_steps_plain(h.steps)) {
		return false
	}
	// 'lblk': a fused line join's block off the handle (gen_ljoin,
	// https://github.com/cx-home/cx-private/issues/2121) — native_lblk_host
	// reads only the site's values, so its kind and shapes are all it holds
	// (without it k-nucleotide's dna/1 had no record and OUT generated it)
	// 'gdrop': a forget site (NGen.gen_fresh_drop) — its shapes and its drops
	// are all it holds (https://github.com/cx-home/cx-core-code/issues/360)
	if h.kind !in ['', 'eff', 'bfn', 'const', 'id', 'cast', 'olen', 'opack', 'opackh', 'strhole', 'seq', 'arr', 'emptyyield', 'absent', 'narrow', 'cn', 'fcomp', 'path', 'pgive', 'lblk', 'gdrop']
		|| (h.jname != '' && !rec_wjoin(h)) || (h.kast.len > 0 && h.kind !in ['seq', 'arr', 'fcomp'])
		|| (h.skinds.len > 0 && h.kind !in ['seq', 'arr']) || (h.steps.len > 0 && h.kind != 'path')
		|| (h.kind !in ['cn', 'fcomp'] && (!isnil(h.cn) || !isnil(h.cd) || h.cslots.len > 0
		|| h.cfree.len > 0)) {
		return false
	}
	// a 'cn' site of another def's node (an inlined callee's, whose
	// scope and def no record names) is written lazily: its shapes and
	// flags, no node — OUT fills it from the unit generated again at its
	// first ask, as a [par] site (cx-core-code#268: spectral-norm's main/1,
	// its [par] maps' compiled-tree fallbacks in times)
	cn_lazy := h.kind == 'cn' && (isnil(ucd) || voidptr(h.cd) != voidptr(ucd))
	if cn_lazy && (!native_parrec_on || isnil(h.cn) || isnil(h.cd)) {
		return false
	}
	rec_counted(mut s, h.kind)
	rec_counted(mut s, h.name)
	if cn_lazy {
		s.write_string('N')
	} else if !rec_scope(mut s, h.ds, ds, prog) {
		return false
	}
	s.write_string('${h.tys.len};')
	for t in h.tys {
		if !rec_ty(mut s, t) {
			return false
		}
	}
	if !rec_ty(mut s, h.rt) {
		return false
	}
	rec_counted(mut s, h.bname)
	rec_counted(mut s, h.op)
	s.write_string('${h.line};${h.col};${h.file};')
	s.write_string(if h.bpack { '1' } else { '0' })
	s.write_string(if h.pre { '1' } else { '0' })
	s.write_string(if h.rd { '1' } else { '0' })
	rec_flags(mut s, h)
	if h.jname != '' {
		// a write of joined chunks written in place (rec_wjoin): the names of
		// its slice, chunks and join defs, read in the site's scope
		s.write_string('J')
		rec_counted(mut s, h.jname)
	}
	if h.kind in ['seq', 'arr'] {
		rec_items(mut s, h)
	}
	if h.kind in ['const', 'cast'] {
		// a scalar outside the native kinds: null, or a keyword's text
		if !rec_knode(mut s, h.knode) {
			return false
		}
	}
	if h.kind == 'path' {
		rec_steps(mut s, h.steps)
	}
	if cn_lazy {
		s.write_string('z')
	} else if h.kind in ['cn', 'fcomp'] && !rec_cn(mut s, h, ucd) {
		return false
	}
	return true
}

// native_rec_line answers a unit's record, or none when its metadata holds
// something OUT cannot resolve by name or value.
fn native_rec_line(key u64, res &NTy, frees []NFree, hnames []string, hosts []NHost, psites []&NParSite, ds &Scope, prog &ProgramState, ucd &CompiledDef) ?string {
	if psites.len > 0 && !native_parrec_on {
		return none
	}
	mut s := strings.new_builder(256)
	s.write_string('${key:016x};')
	if !rec_ty(mut s, res) {
		return none
	}
	s.write_string('F${frees.len};')
	for fr in frees {
		if !rec_scope(mut s, fr.ds, ds, prog) {
			return none
		}
		rec_counted(mut s, fr.name)
		s.write_string(if fr.cap { '1' } else { '0' })
		s.write_string(if fr.frame { '1' } else { '0' })
	}
	s.write_string('N${hnames.len};')
	for nm in hnames {
		rec_counted(mut s, nm)
	}
	s.write_string('H${hosts.len};')
	for h in hosts {
		if !rec_host(mut s, h, ds, prog, ucd) {
			return none
		}
	}
	if psites.len > 0 {
		// the sites by count: OUT fills them by generating the unit again at
		// a site's first ask (native_par_lazy_fill); a unit with none writes
		// no P, its record as before
		s.write_string('P${psites.len};')
	}
	return s.str()
}

// native_rec_worker answers the record's form of a [par] site's worker's
// host sites (Y<n>; and each site as the H block writes it, named against
// the site's unit's scope): '' when it makes none, none when one is a node
// of a compiled tree ('cn', 'fcomp') or names something OUT cannot resolve
// (cx-core-code#268: regex-redux' [par] map calls re:compile, re:find-all)
fn native_rec_worker(ps &NParSite) ?string {
	if ps.whosts.len == 0 {
		return ''
	}
	if isnil(ps.rds) {
		return none
	}
	mut s := strings.new_builder(128)
	s.write_string('Y${ps.whosts.len};')
	for h in ps.whosts {
		if h.kind in ['cn', 'fcomp'] || !rec_host(mut s, h, ps.rds, ps.prog, unsafe { nil }) {
			return none
		}
	}
	return s.str()
}

// native_rec_note files a unit's record (the training run, under g_native_mu)
fn native_rec_note(id string, line string) {
	g_native_recs[id] = line
}

// native_recs_write writes the records so far to the emit dir (recs.txt:
// `<identity><TAB><record>` per line), for `cx build --native` to put in the
// table; under g_native_mu as native_seeds_write
fn native_recs_write() ! {
	g_native_mu.lock()
	mut ks := g_native_recs.keys()
	ks.sort()
	mut s := strings.new_builder(1024)
	for k in ks {
		s.writeln('${k}\t${g_native_recs[k]}')
	}
	g_native_mu.unlock()
	os.write_file(os.join_path(native_emit_dir, 'recs.txt'), s.str())!
}

// native_rec_index reads the records text (a line a record: its identity, a
// tab, the record) into INTO, each identity and record a view of TEXT — no
// line is copied (cx-core-code#268: the text was copied out of the image, then
// line by line, then each line's two halves: 47 KB allocated for
// reverse-complement's 15.5 KB of records at its first native call). TEXT
// must outlive INTO.
fn native_rec_index(text string, mut into map[string]string) {
	mut at := 0
	for at < text.len {
		mut end := at
		for end < text.len && text[end] != `\n` {
			end++
		}
		mut tab := at
		for tab < end && text[tab] != `\t` {
			tab++
		}
		if tab < end {
			into[module_loader_view(text, at, tab - at)] = module_loader_view(text, tab + 1,
				end - tab - 1)
		}
		at = end + 1
	}
}

// native_rec_take answers OUT's record for the call, its scopes resolved, or
// none (the unit is generated as before). Under g_native_mu.
fn native_rec_take(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, host &MatchEnv, sig []&NTy, prog &ProgramState) ?NRec {
	if !native_recs_on {
		return none
	}
	if !g_native_rec_read {
		g_native_rec_read = true
		// a view of the image's literal, which lives as long as the program
		native_rec_index(unsafe { (&u8(C.cxn_aot_recs())).vstring() }, mut g_native_rec_in)
	}
	if g_native_rec_in.len == 0 {
		return none
	}
	id := native_rec_id(cd, cap, host, sig) or {
		if native_trace {
			native_tr('cx-native: rec miss ${cd.sname}/${cd.nparam}: no identity')
		}
		return none
	}
	line := g_native_rec_in[id] or {
		if native_trace {
			native_tr('cx-native: rec miss ${cd.sname}/${cd.nparam}: no record for ${id}')
		}
		return none
	}
	rec := native_rec_parse(line, ds, prog, cd) or {
		if native_trace {
			native_tr('cx-native: rec miss ${cd.sname}/${cd.nparam}: record unread ${id}')
		}
		return none
	}
	if (rec.npsites > 0 || rec.clazy.len > 0) && !native_parrec_on {
		// the A/B arm in OUT too: a unit with [par] map sites is generated at
		// its first call, as before cx-core-code#268
		if native_trace {
			native_tr('cx-native: rec miss ${cd.sname}/${cd.nparam}: [par] sites, CX_NATIVE_PARREC=0')
		}
		return none
	}
	return rec
}

fn (mut p NSeedParser) int_to(end u8) ?int {
	start := p.i
	if p.i < p.s.len && p.s[p.i] == `-` {
		p.i++
	}
	for p.i < p.s.len && p.s[p.i].is_digit() {
		p.i++
	}
	if p.i == start || p.i >= p.s.len || p.s[p.i] != end {
		return none
	}
	v := p.s[start..p.i].int()
	p.i++
	return v
}

fn (mut p NSeedParser) flag() ?bool {
	if p.take(`1`) {
		return true
	}
	if p.take(`0`) {
		return false
	}
	return none
}

// rec_ty reads a host site's type. The types a record's sites have in common
// are one type (p.tys, by the type's text; a `#` number-opaque one by its own):
// a unit of 99 sites read 240 types of 160 bytes each for five different ones
// (cx-core-code#268). A type is never written after it is made.
fn (mut p NSeedParser) rec_ty() ?&NTy {
	num := p.take(`#`)
	t := p.counted()?
	if t == '' {
		if num {
			return none
		}
		return unsafe { &NTy(nil) }
	}
	key := if num { '#' + t } else { t }
	if r := p.tys[key] {
		return r
	}
	mut r := native_ty_of_seed(t)?
	if num {
		r = &NTy{
			...*r
			num: true
		}
	}
	p.tys[key] = r
	return r
}

// rec_flags reads what rec_flags wrote
// NRecFlags is what rec_flags wrote for one host site
struct NRecFlags {
	own    []bool
	drop   []int
	keep   bool
	kskip  bool
	perr   bool
	kleave bool
	nores  bool
}

fn (mut p NSeedParser) rec_flags() ?NRecFlags {
	if !p.take(`o`) {
		return none
	}
	no := p.int_to(`;`)?
	mut own := []bool{cap: no}
	for _ in 0 .. no {
		own << p.flag()?
	}
	if !p.take(`d`) {
		return none
	}
	nd := p.int_to(`;`)?
	mut drop := []int{cap: nd}
	for _ in 0 .. nd {
		drop << p.int_to(`;`)?
	}
	keep := p.flag()?
	kskip := p.flag()?
	perr := p.flag()?
	kleave := p.flag()?
	nores := p.flag()?
	return NRecFlags{
		own:    own
		drop:   drop
		keep:   keep
		kskip:  kskip
		perr:   perr
		kleave: kleave
		nores:  nores
	}
}

// rec_items reads what rec_items wrote: the item kinds and stand-in nodes that
// read as the items did (a sequence literal, a bare word by its name, or a
// node that is neither)
fn (mut p NSeedParser) rec_items() ?([]string, []cx.ProgramNode) {
	if !p.take(`k`) {
		return none
	}
	nk := p.int_to(`;`)?
	mut ks := []string{cap: nk}
	for _ in 0 .. nk {
		ks << p.counted()?
	}
	if !p.take(`a`) {
		return none
	}
	na := p.int_to(`;`)?
	mut asts := []cx.ProgramNode{cap: na}
	for _ in 0 .. na {
		if p.take(`L`) {
			asts << cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{
				kind: .sequence_lit
			}))
		} else if p.take(`B`) {
			asts << cx.ProgramNode(cx.program_call(cx.ProgramCallFields{
				name: p.counted()?
			}))
		} else if p.take(`O`) {
			asts << cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{
				kind: .int_lit
			}))
		} else {
			return none
		}
	}
	return ks, asts
}

fn (mut p NSeedParser) rec_scope(ds &Scope, prog &ProgramState) ?&Scope {
	if p.take(`N`) {
		return unsafe { &Scope(nil) }
	}
	if p.take(`D`) {
		return unsafe { ds }
	}
	if p.take(`M`) {
		k := p.counted()?
		if isnil(prog) {
			return none
		}
		mut pm := unsafe { &ProgramState(prog) }
		return pm.module_scope_get(k)
	}
	return none
}

// rec_host reads one host site of a record back (rec_host's), its scope
// resolved, and whether it is a 'cn' site filled at its first ask
fn (mut p NSeedParser) rec_host(ds &Scope, prog &ProgramState, ucd &CompiledDef) ?(NHost, bool) {
	mut lazy := false
	kind := p.counted()?
	name := p.counted()?
	sc := p.rec_scope(ds, prog)?
	nt := p.int_to(`;`)?
	mut tys := []&NTy{cap: nt}
	for _ in 0 .. nt {
		tys << p.rec_ty()?
	}
	rt := p.rec_ty()?
	bname := p.counted()?
	op := p.counted()?
	line_ := p.int_to(`;`)?
	col := p.int_to(`;`)?
	file := p.int_to(`;`)?
	bpack := p.flag()?
	pre := p.flag()?
	rd := p.flag()?
	fl := p.rec_flags()?
	mut jname := ''
	if kind == 'eff' && p.take(`J`) {
		jname = p.counted()?
		if !jname.starts_with(native_wjoin_tag) || jname.count('|') != 3 {
			return none
		}
	}
	mut skinds := []string{}
	mut kast := []cx.ProgramNode{}
	if kind in ['seq', 'arr'] {
		skinds, kast = p.rec_items()?
	}
	mut knode := cx.Node{}
	if kind in ['const', 'cast'] {
		if p.take(`z`) {
			knode = cx.mk_null()
		} else if p.take(`k`) {
			knode = cx.mk_scalar(.atom_type, cx.sv_string(p.counted()?))
		} else {
			return none
		}
	}
	mut steps := []cx.ProgramPathStep{}
	if kind == 'path' {
		if !p.take(`p`) {
			return none
		}
		ns := p.int_to(`;`)?
		if ns < 1 {
			return none
		}
		for _ in 0 .. ns {
			sk := p.int_to(`;`)?
			if sk < 0 || sk > int(cx.PathStepKind.parent) {
				return none
			}
			sname := p.counted()?
			steps << cx.ProgramPathStep{
				kind: unsafe { cx.PathStepKind(sk) }
				name: sname
			}
		}
	}
	mut cn := &CN(unsafe { nil })
	mut hcd := &CompiledDef(unsafe { nil })
	mut cslots := []int{}
	mut cfree := []string{}
	mut klet := &FjLet(unsafe { nil })
	if kind == 'cn' && p.take(`z`) {
		// an inlined callee's node: filled at its first ask
		lazy = true
	} else if kind in ['cn', 'fcomp'] {
		// the node at its place in OUT's own tree of the def, checked
		// against the kind, name and tree size the training run wrote
		if !p.take(`c`) || isnil(ucd) || isnil(ucd.root) {
			return none
		}
		at := p.int_to(`;`)?
		ck := p.int_to(`;`)?
		cname := p.counted()?
		total := p.int_to(`;`)?
		ns := p.int_to(`;`)?
		for _ in 0 .. ns {
			cslots << p.int_to(`;`)?
		}
		nfr := p.int_to(`;`)?
		for _ in 0 .. nfr {
			cfree << p.counted()?
		}
		mut w := CnRecWalk{
			want: at
		}
		w.walk(ucd.root)
		if w.n != total || isnil(w.found) || int(w.found.k) != ck || w.found.name != cname {
			return none
		}
		for sl in cslots {
			if sl < 0 || sl >= ucd.nslots {
				return none
			}
		}
		cn = w.found
		hcd = unsafe { ucd }
		if kind == 'fcomp' {
			// the comprehension's one AST and its hole names, off the node
			// (the training run wrote the names it read: they must agree)
			if cn.k != .fcomp || cn.c.asts.len != 1 || cslots.len > 0 || cn.c.keys != cfree {
				return none
			}
			kast = cn.c.asts.clone()
			// the [?let] hint the node carries (gen_fcomp's klet: n.klet): a
			// let-bound join is answered from its matches (fcomp_eval_keep:
			// cx-core-code#270's fused sums, #309's keep), not gathered whole —
			// without it OUT's join read 6.40-7.00 ms on x86 against the
			// interpreter's 1.61-2.16 (https://github.com/cx-home/cx-core-code/issues/364)
			klet = cn.c.klet
		}
	}
	return NHost{
		jname:  jname
		cn:     cn
		cd:     hcd
		cslots: cslots
		cfree:  cfree
		kind:   kind
		name:   name
		ds:     unsafe { sc }
		tys:    tys
		rt:     rt
		bname:  bname
		op:     op
		line:   line_
		col:    col
		file:   file
		bpack:  bpack
		pre:    pre
		rd:     rd
		knode:  knode
		own:    fl.own
		drop:   fl.drop
		keep:   fl.keep
		kskip:  fl.kskip
		perr:   fl.perr
		kleave: fl.kleave
		nores:  fl.nores
		skinds: skinds
		kast:   kast
		klet:   klet
		steps:  steps
	}, lazy
}

// native_rec_parse reads a record back, its scopes resolved against the call's
// defining scope and the program's module scopes; none on any mismatch
fn native_rec_parse(line string, ds &Scope, prog &ProgramState, ucd &CompiledDef) ?NRec {
	mut p := NSeedParser{
		s: line
	}
	if line == native_rec_refused_line {
		if !native_refrec_on {
			return none
		}
		return NRec{
			refused: true
		}
	}
	semi := line.index(';') or { return none }
	key := line[..semi].parse_uint(16, 64) or { return none }
	p.i = semi + 1
	res := p.rec_ty()?
	if !p.take(`F`) {
		return none
	}
	nf := p.int_to(`;`)?
	mut frees := []NFree{cap: nf}
	for _ in 0 .. nf {
		sc := p.rec_scope(ds, prog)?
		nm := p.counted()?
		c := p.flag()?
		f := p.flag()?
		frees << NFree{
			ds:    unsafe { sc }
			name:  nm
			cap:   c
			frame: f
		}
	}
	if !p.take(`N`) {
		return none
	}
	nn := p.int_to(`;`)?
	mut hnames := []string{cap: nn}
	for _ in 0 .. nn {
		hnames << p.counted()?
	}
	if !p.take(`H`) {
		return none
	}
	nh := p.int_to(`;`)?
	mut hosts := []NHost{cap: nh}
	mut clazy := []int{}
	for _ in 0 .. nh {
		h, lz := p.rec_host(ds, prog, ucd)?
		if lz {
			clazy << hosts.len
		}
		hosts << h
	}
	mut np := 0
	if p.take(`P`) {
		np = p.int_to(`;`)?
		if np < 1 {
			return none
		}
	}
	mut gf := 0
	if p.take(`G`) {
		gf = p.int_to(`;`)?
		if gf < 1 || gf > 7 {
			return none
		}
	}
	mut wk := []u64{len: np}
	mut wptr := []bool{len: np}
	mut wopq := []bool{len: np}
	mut wh := [][]NHost{len: np}
	for p.take(`W`) {
		wi := p.int_to(`,`)?
		if wi < 0 || wi >= np {
			return none
		}
		rest := line[p.i..]
		comma := rest.index(',') or { return none }
		k := rest[..comma].parse_uint(16, 64) or { return none }
		p.i += comma + 1
		wp := p.flag()?
		if !p.take(`;`) || k == 0 {
			return none
		}
		wk[wi] = k
		wptr[wi] = wp
		if p.take(`Q`) {
			if !p.take(`;`) {
				return none
			}
			wopq[wi] = true
		}
		if p.take(`Y`) {
			ny := p.int_to(`;`)?
			mut hs := []NHost{cap: ny}
			for _ in 0 .. ny {
				h, lz := p.rec_host(ds, prog, unsafe { nil })?
				if lz || h.kind in ['cn', 'fcomp'] {
					return none
				}
				hs << h
			}
			wh[wi] = hs
		}
	}
	if p.i != line.len {
		return none
	}
	return NRec{
		wk:      wk
		wptr:    wptr
		wopq:    wopq
		wh:      wh
		gf:      gf
		key:     key
		res:     res
		frees:   frees
		hnames:  hnames
		hosts:   hosts
		npsites: np
		clazy:   clazy
	}
}

module store

import cxstore

// store_refs_merge_group.v — the byte-level merge of the top `k` refs levels
// in ONE pass (cx-platform-store#26; store.md §10.1 Refs images). A commit's
// level merges joined two levels at a time, so each record was copied once per
// doubling of its level (~5.5 copies a record under the cap at 10,000-row
// commits). A group merge copies the records of k adjacent CXREFS05 levels
// once, and its image is the image the pairwise merges write one after the
// other — merge(merge(merge(l0, l1), l2), …) — byte for byte
// (store_refs_merge_group_test.v): the same records in the same order, the
// highest level's record winning a key, a key a higher level removed gone, a
// removal of a ref a level below the group still holds kept, and the erased
// set and live counts of the top level.
//
// How each key settles, the levels bottom first: a removal clears what the
// levels under it gave; a NEW record (the key absent below it) restarts the
// key at that record; an override takes the value and keeps the record that
// placed the key in the group (its "anchor") — the anchor's key bytes, flag and
// position are the merged record's, the highest record's value fields are its
// value. New records are written in each level's insertion order, levels
// bottom first; overrides anchored below the top level follow in key order,
// then the top level's own overrides in key order — the order the pairwise
// merges produce.

// ColdGroupEnt — one entry of a level's sorted index or of its sorted
// removals during a group merge
struct ColdGroupCur {
mut:
	lvl  int
	dead bool
	i    int
	n    int
}

// cold_group_ent answers the record (or removal entry) offset under a cursor
fn cold_group_ent(l &ColdRefs, alias bool, cur &ColdGroupCur) int {
	if alias {
		return if cur.dead { int(l.im.u64(l.dai + 8 * cur.i)) } else { l.alias_sorted_rec(cur.i) }
	}
	return if cur.dead { int(l.im.u64(l.ddi + 8 * cur.i)) } else { l.doc_sorted_rec(cur.i) }
}

// cold_group_order compares two entries in key order: a doc record's key field
// sits one byte in, a doc removal is the field itself; an alias record and an
// alias removal both hold a u32 length and the name (the record's length
// carries its override bit)
fn cold_group_order(alias bool, c &ColdRefs, x int, xdead bool, d &ColdRefs, y int, ydead bool) int {
	if !alias {
		return cold_k16_order(c, if xdead { x } else { x + 1 }, d, if ydead { y } else { y + 1 })
	}
	nx := if xdead { int(c.im.u32(x)) } else { c.alias_nlen(x) }
	ny := if ydead { int(d.im.u32(y)) } else { d.alias_nlen(y) }
	c.im.ensure(x + 4, nx)
	d.im.ensure(y + 4, ny)
	mut ta := [cold_stack_key]u8{}
	mut tb := [cold_stack_key]u8{}
	return cold_bytes_order(c.im.span(x + 4, nx, &ta[0]), 0, nx, d.im.span(y + 4, ny, &tb[0]), 0, ny)
}

// ColdGroupPlan — how a group merge's keys settled: per level, its records
// that anchor a surviving key (record -> the winning record, level << 32 |
// offset), and the surviving anchors in key order
struct ColdGroupPlan {
mut:
	anc  []ColdRecMap
	klvl []int
	krec []int
}

// cold_group_plan settles every key the group's levels (g .. top) hold or
// remove, in one k-way pass over their sorted indexes and removals
fn cold_group_plan(levels []&ColdRefs, g int, alias bool) ColdGroupPlan {
	mut p := ColdGroupPlan{}
	mut curs := []ColdGroupCur{}
	mut eq := []int{}
	mut off := []voidptr{}
	cold_group_plan_in(levels, g, alias, mut p, mut curs, mut eq, mut off, cold_scratch_hold)
	return p
}

// cold_group_plan_in is cold_group_plan into `p`, its lists and the cursors'
// reused (ColdMergeScratch, cx-platform-store#99)
fn cold_group_plan_in(levels []&ColdRefs, g int, alias bool, mut p ColdGroupPlan, mut curs []ColdGroupCur, mut eq []int, mut off []voidptr, om i64) {
	t := levels.len - 1
	unsafe { curs.grow_len(-curs.len) }
	mut total := 0
	mut ns_all := []int{cap: t + 1 - g}
	for li in g .. t + 1 {
		l := levels[li]
		ns := if alias { l.nalias } else { l.ndocs }
		nd := if alias { l.nda } else { l.ndd }
		ns_all << ns
		total += ns
		curs << ColdGroupCur{
			lvl: li
			n:   ns
		}
		curs << ColdGroupCur{
			lvl:  li
			dead: true
			n:    nd
		}
	}
	cold_rec_maps_in(mut p.anc, ns_all, mut off, om)
	cold_ints_in(mut p.klvl, total, mut off, om)
	cold_ints_in(mut p.krec, total, mut off, om)
	cold_ints_in(mut eq, curs.len, mut off, om)
	for {
		// the smallest key under any cursor, and every cursor on it
		mut m := -1
		mut ment := 0
		eq.clear()
		for ci, cur in curs {
			if cur.i >= cur.n {
				continue
			}
			l := levels[cur.lvl]
			e := cold_group_ent(l, alias, cur)
			if m < 0 {
				m = ci
				ment = e
				eq << ci
				continue
			}
			mc := curs[m]
			o := cold_group_order(alias, l, e, cur.dead, levels[mc.lvl], ment, mc.dead)
			if o < 0 {
				m = ci
				ment = e
				eq.clear()
				eq << ci
			} else if o == 0 {
				eq << ci
			}
		}
		if m < 0 {
			break
		}
		// settle the key, the levels bottom first (cursors are in level order,
		// a level's removal after its records: the removal applies first)
		mut alvl := -1
		mut arec := 0
		mut tlvl := -1
		mut trec := 0
		mut last := -1
		for x := 0; x < eq.len; x++ {
			cur := curs[eq[x]]
			if cur.lvl != last {
				last = cur.lvl
				// this level's removal (the next cursor) clears the key first
				if x + 1 < eq.len && curs[eq[x + 1]].lvl == cur.lvl && curs[eq[x + 1]].dead {
					alvl = -1
					tlvl = -1
				} else if cur.dead {
					alvl = -1
					tlvl = -1
					continue
				}
			}
			if cur.dead {
				continue
			}
			l := levels[cur.lvl]
			rec := cold_group_ent(l, alias, cur)
			isnew := if alias { l.alias_new_at(rec) } else { l.doc_new_at(rec) }
			tlvl = cur.lvl
			trec = rec
			if isnew || alvl < 0 {
				alvl = cur.lvl
				arec = rec
			}
		}
		if alvl >= 0 {
			p.anc[alvl - g].set(arec, (i64(tlvl) << 32) | i64(u32(trec)))
			p.klvl << alvl
			p.krec << arec
		}
		for ci in eq {
			curs[ci].i++
		}
	}
}

// cold_merge_dead_group — the docs and aliases the group's levels remove that
// a level below the group still holds (cold_merge_dead for k levels)
fn cold_merge_dead_group(s &ColdStack, g int) ([]string, []string) {
	mut dead_docs := []string{}
	mut dseen := map[string]bool{}
	mut dead_alias := []string{}
	mut aseen := map[string]bool{}
	for li in g .. s.levels.len {
		l := s.levels[li]
		for i in 0 .. l.ndd {
			key := l.dead_doc_at(i)
			if key in dseen {
				continue
			}
			dseen[key] = true
			lv, _ := s.doc_lookup(key, g)
			if lv >= 0 {
				dead_docs << key
			}
		}
		for i in 0 .. l.nda {
			n := l.dead_alias_at(i)
			if n in aseen {
				continue
			}
			aseen[n] = true
			lv, _ := s.alias_lookup(n, g)
			if lv >= 0 {
				dead_alias << n
			}
		}
	}
	return dead_docs, dead_alias
}

// cold_group_win splits a plan's winner into its level and record
@[inline]
fn cold_group_win(v i64) (int, int) {
	return int(v >> 32), int(u32(v & 0xffffffff))
}

// cold_merge_group_to writes the merge of the stack's levels g .. top (all
// CXREFS05, at least two) into `sp`, as cold_merge_join_to writes a pair: an
// open ColdSpill streams it to its file (answering no bytes, the image's name
// in sp.sum), a closed one leaves it in the answer
fn cold_merge_group_to(s &ColdStack, g int, mut sp ColdSpill) ![]u8 {
	mut scr := ColdMergeScratch{}
	return cold_merge_group_to_s(s, g, mut sp, mut scr)
}

// cold_merge_group_to_s is cold_merge_group_to on `scr`'s lists, reused
// (ColdMergeScratch, cx-platform-store#99): the plans, the record maps and the
// merged records' offsets, flags and filter hashes
fn cold_merge_group_to_s(s0 &ColdStack, g int, mut sp ColdSpill, mut scr ColdMergeScratch) ![]u8 {
	// cached levels are read whole through mappings of their own
	// (cx-private#2037 M1)
	s := s0.scan_view()
	defer {
		s.scan_end(s0)
	}
	// slice 6b: a big merge works on a scratch of its own, its big lists
	// outside the collected heap; a small one on `scr`, held (store_refs_merge_alloc.v)
	mut recs := i64(0)
	if g >= 0 && g < s.levels.len {
		for li in g .. s.levels.len {
			recs += i64(s.levels[li].ndocs) + i64(s.levels[li].nalias)
		}
	}
	if recs < cold_scratch_big_recs {
		return cold_merge_group_to_s0(s, g, mut sp, mut scr, cold_scratch_hold)
	}
	mut own := ColdMergeScratch{}
	img := cold_merge_group_to_s0(s, g, mut sp, mut own, cold_scratch_off_min) or {
		cold_merge_scratch_end(mut own)
		return err
	}
	cold_merge_scratch_end(mut own)
	return img
}

// cold_merge_group_to_s0 is the merge; its caller ends the scratch (slice 6b:
// the blocks a big merge took outside the collected heap are freed there)
fn cold_merge_group_to_s0(s &ColdStack, g int, mut sp ColdSpill, mut scr ColdMergeScratch, om i64) ![]u8 {
	levels := s.levels
	t := levels.len - 1
	if g < 0 || g >= t {
		return error('refs merge: a group needs two levels (from ${g} of ${levels.len})')
	}
	mut body := 0
	for li in g .. t + 1 {
		if !levels[li].v5 {
			return error('refs merge: a group merge reads CXREFS05 levels only')
		}
		body += levels[li].im.body
	}
	top := levels[t]
	// cx-platform-store#99 P3c: the merge's bytes by part (store_refs_merge_alloc.v)
	mut zm := gc_thread_allocated()
	mut img := []u8{cap: sp.buf_cap(cold_refs_head4 + body)}
	// P9X: a keyed image (CXREFS06) while CX_2037_KIDX is on
	kx := kidx_on()
	img << if kx { cold_refs_magic6.bytes() } else { cold_refs_magic5.bytes() }
	for _ in 0 .. 16 {
		cold_put_u64(mut img, 0)
	}
	img << cold_filter_tag.bytes()
	cold_put_u64(mut img, 0)
	cold_put_u64(mut img, 0)
	if kx {
		cold_put_u64(mut img, 0)
		cold_put_u64(mut img, 0)
	}
	zm = cold_merge_lap(cma_records, zm)
	// docs
	cold_group_plan_in(levels, g, false, mut scr.dplan, mut scr.curs, mut scr.eq, mut scr.off, om)
	zm = cold_merge_lap(cma_plan, zm)
	mut nd := 0
	mut nds := []int{cap: t + 1 - g}
	for li in g .. t + 1 {
		nd += levels[li].ndocs
		nds << levels[li].ndocs
	}
	cold_join_out_in(mut scr.dout, nd, mut scr.off, om)
	zm = cold_merge_lap(cma_joinout, zm)
	cold_rec_maps_in(mut scr.douts, nds, mut scr.off, om)
	zm = cold_merge_lap(cma_maps, zm)
	for li in g .. t + 1 {
		l := levels[li]
		for j in 0 .. l.ndo {
			rec := l.doc_order_rec(j)
			if v := scr.dplan.anc[li - g].get(rec) {
				wl, wr := cold_group_win(v)
				scr.douts[li - g].set(rec, cold_join_doc_put(mut img, mut scr.dout, mut sp, l, rec,
					levels[wl], wr, false)!)
			}
		}
	}
	for pass in 0 .. 2 {
		// overrides anchored below the top in key order, then the top's own
		for x, al in scr.dplan.klvl {
			if (pass == 0) == (al == t) {
				continue
			}
			l := levels[al]
			rec := scr.dplan.krec[x]
			if l.doc_new_at(rec) {
				continue
			}
			v := scr.dplan.anc[al - g].get(rec) or { return error('refs merge: doc anchor lost') }
			wl, wr := cold_group_win(v)
			scr.douts[al - g].set(rec, cold_join_doc_put(mut img, mut scr.dout, mut sp, l, rec,
				levels[wl], wr, true)!)
		}
	}
	zm = cold_merge_lap(cma_records, zm)
	// aliases, likewise
	cold_group_plan_in(levels, g, true, mut scr.aplan, mut scr.curs, mut scr.eq, mut scr.off, om)
	zm = cold_merge_lap(cma_plan, zm)
	mut na := 0
	mut nas := []int{cap: t + 1 - g}
	for li in g .. t + 1 {
		na += levels[li].nalias
		nas << levels[li].nalias
	}
	cold_join_out_in(mut scr.aout, na, mut scr.off, om)
	zm = cold_merge_lap(cma_joinout, zm)
	cold_rec_maps_in(mut scr.aouts, nas, mut scr.off, om)
	zm = cold_merge_lap(cma_maps, zm)
	for li in g .. t + 1 {
		l := levels[li]
		for j in 0 .. l.nao {
			rec := l.alias_order_rec(j)
			if v := scr.aplan.anc[li - g].get(rec) {
				wl, wr := cold_group_win(v)
				scr.aouts[li - g].set(rec, cold_join_alias_put(mut img, mut scr.aout, mut sp, l,
					rec, levels[wl], wr, false)!)
			}
		}
	}
	for pass in 0 .. 2 {
		for x, al in scr.aplan.klvl {
			if (pass == 0) == (al == t) {
				continue
			}
			l := levels[al]
			rec := scr.aplan.krec[x]
			if l.alias_new_at(rec) {
				continue
			}
			v := scr.aplan.anc[al - g].get(rec) or { return error('refs merge: alias anchor lost') }
			wl, wr := cold_group_win(v)
			scr.aouts[al - g].set(rec, cold_join_alias_put(mut img, mut scr.aout, mut sp, l, rec,
				levels[wl], wr, true)!)
		}
	}
	zm = cold_merge_lap(cma_records, zm)
	// the erased set and the removals of lower refs
	erased := top.erased()!
	dead_docs, dead_alias := cold_merge_dead_group(s, g)
	er_at := sp.pos(img)
	for e in erased {
		cold_put_k16(mut img, e[0])
		refs_put_u32(mut img, e[1].len)
		cxstore.bytes_put_ptr(mut img, e[1].str, e[1].len)
		sp.spill(mut img)!
	}
	mut dd := dead_docs.clone()
	dd.sort()
	mut dd_off := []i64{cap: dd.len}
	for key in dd {
		dd_off << sp.pos(img)
		cold_put_k16(mut img, key)
		sp.spill(mut img)!
	}
	mut da := dead_alias.clone()
	da.sort()
	mut da_off := []i64{cap: da.len}
	for n in da {
		da_off << sp.pos(img)
		refs_put_u32(mut img, n.len)
		cxstore.bytes_put_ptr(mut img, n.str, n.len)
		sp.spill(mut img)!
	}
	zm = cold_merge_lap(cma_dead, zm)
	// the sorted indexes: the surviving anchors in key order
	mut dk := kidx_runs(true)
	di_at := sp.pos(img)
	for x, al in scr.dplan.klvl {
		o := scr.douts[al - g].get(scr.dplan.krec[x]) or {
			return error('refs merge: doc record lost')
		}
		if kx {
			dk.add(levels, al, scr.dplan.krec[x], o, mut img, mut sp)!
		} else {
			cold_put_u64(mut img, o)
			sp.spill(mut img)!
		}
	}
	if kx {
		dk.flush(levels, mut img, mut sp)!
	}
	do_at := sp.pos(img)
	mut ndo := 0
	for x, o in scr.dout.off {
		if scr.dout.new[x] {
			cold_put_u64(mut img, o)
			sp.spill(mut img)!
			ndo++
		}
	}
	mut ak := kidx_runs(false)
	ai_at := sp.pos(img)
	for x, al in scr.aplan.klvl {
		o := scr.aouts[al - g].get(scr.aplan.krec[x]) or {
			return error('refs merge: alias record lost')
		}
		if kx {
			ak.add(levels, al, scr.aplan.krec[x], o, mut img, mut sp)!
		} else {
			cold_put_u64(mut img, o)
			sp.spill(mut img)!
		}
	}
	if kx {
		ak.flush(levels, mut img, mut sp)!
	}
	ao_at := sp.pos(img)
	mut nao := 0
	for x, o in scr.aout.off {
		if scr.aout.new[x] {
			cold_put_u64(mut img, o)
			sp.spill(mut img)!
			nao++
		}
	}
	ddi_at := sp.pos(img)
	for o in dd_off {
		cold_put_u64(mut img, o)
		sp.spill(mut img)!
	}
	dai_at := sp.pos(img)
	for o in da_off {
		cold_put_u64(mut img, o)
		sp.spill(mut img)!
	}
	df_at := sp.pos(img)
	cold_filter_put(mut img, scr.dout.fh)
	sp.spill(mut img)!
	af_at := sp.pos(img)
	cold_filter_put(mut img, scr.aout.fh)
	sp.spill(mut img)!
	sp.set_u64(mut img, cold_refs_head4 + 8, i64(df_at))
	sp.set_u64(mut img, cold_refs_head4 + 16, i64(af_at))
	if kx {
		sp.set_u64(mut img, cold_refs_head4 + 24, sp.pos(img))
		kidx_put_pres(mut img, dk.pres, dk.starts)
		sp.spill(mut img)!
		sp.set_u64(mut img, cold_refs_head4 + 32, sp.pos(img))
		kidx_put_pres(mut img, ak.pres, ak.starts)
		sp.spill(mut img)!
	}
	for x, v in [i64(scr.dout.off.len), i64(scr.aout.off.len), i64(erased.len), i64(di_at),
		i64(do_at), i64(ai_at), i64(ao_at), i64(er_at), i64(ndo), i64(nao), i64(dd.len), i64(da.len),
		i64(ddi_at), i64(dai_at), i64(top.live_d), i64(top.live_a)] {
		sp.set_u64(mut img, 8 + 8 * x, v)
	}
	sp.seal(mut img)!
	zm = cold_merge_lap(cma_tail, zm)
	if sp.on {
		return []u8{}
	}
	return img
}

// cold_merge_group is cold_merge_group_to into memory
fn cold_merge_group(s &ColdStack, g int) ![]u8 {
	mut sp := ColdSpill{}
	return cold_merge_group_to(s, g, mut sp)
}

// cold_group_fanin — how many levels a commit's group merge waits for
// (cx-platform-store#26): a record is copied about once per factor of five its
// level grows by, against once per doubling for a pair
const cold_group_fanin = 5

// store_columnar_merge_group answers how many of the top levels (record
// counts `sizes`, bottom first) a columnar commit merges next, 0 for none.
// The group grows down from the top while the next level holds no more than
// the group above it (10 % slack) and the merged level stays under the cold
// cap; it merges once it is cold_group_fanin levels deep. Levels of a size
// merge in fives, so a record is copied about three times under the cap at
// 10,000-record commits where pairs copied it about five and a half times;
// a level bigger than everything above it waits, so the stack's depth stays
// near the pairwise policy's whatever the commits' sizes.
fn store_columnar_merge_group(sizes []int, cap int) int {
	n := sizes.len
	if n < 2 {
		return 0
	}
	mut sum := i64(sizes[n - 1])
	mut q := 1
	for q < n {
		older := i64(sizes[n - 1 - q])
		if older * 10 > sum * 11 || sum + older > i64(cap) {
			break
		}
		sum += older
		q++
	}
	return if q >= cold_group_fanin { q } else { 0 }
}

module store

import code { is_err_value, mk_err, render_canonical }
import cx
import encoding.hex
import time

// store_group_pitr.v — backup and point-in-time restore of a replication
// group (distributed_store.md §5.2; cx-platform-store#18 window 8). The
// leaseholder appends the log entries it has applied, and the heads of the
// group journal's streams, to a backup journal (tenant `pitr`, one stream
// per group) every 500 ms; `[$store:group-restore …]` applies a backup to an
// empty store up to a head-set through the voters' own apply, comparing the
// heads every segment recorded and recomputing every hash at the end.

const grp_pitr_every = 500 * time.millisecond
const grp_pitr_lease_margin = i64(200) * 1_000_000
const grp_pitr_tenant = 'pitr'

// GrpPitr — one group's copy: the backup journal's handle and the last log
// index it holds (known once read back from the backup)
@[heap]
struct GrpPitr {
	url string
mut:
	h     cx.Node
	open  bool
	known bool
	last  u64
}

// grp_pitr_run ships `group`'s log to its backup while the host runs
fn grp_pitr_run(mut gs GroupServe, group string) {
	for {
		time.sleep(grp_pitr_every)
		mut h := gs.host
		if h == unsafe { nil } {
			continue
		}
		if h.is_stopping() {
			return
		}
		gs.pitr_ship(group) or {
			if !h.quiet {
				eprintln('cx store-serve[group]: group ${group} backup: ${err.msg()}')
			}
		}
	}
}

// pitr_ship appends one segment, at the leaseholder with at least 200 ms of
// its lease left; a node without the lease forgets where the backup ends,
// and reads it back when it holds the lease again
fn (mut gs GroupServe) pitr_ship(group string) ! {
	mut p := gs.pitr[group] or { return }
	mut host := gs.host
	st := host.status(group) or { return }
	if !st.leaseholder || host.lease_left(group) < grp_pitr_lease_margin {
		p.known = false
		return
	}
	if !p.open {
		bh := jrn_open([store_str(p.url), store_str(grp_pitr_tenant), cx.mk_empty_map()]) or {
			return error('cannot open the backup ${p.url}')
		}
		if is_err_value(bh) {
			return error('cannot open the backup ${p.url}: ${render_canonical(bh)}')
		}
		p.h = bh
		p.open = true
		p.known = false
	}
	if !p.known {
		head := jrn_head([p.h, store_str(group)]) or { cx.mk_empty_map() }
		p.last = grp_pitr_segment_last(head)
		p.known = true
	}
	applied, heads := gs.pitr_cut(group)!
	if applied <= p.last {
		return
	}
	if p.last + 1 < host.log_first(group) {
		// the log no longer holds the backup's next entry: an image first
		// (§5.2 An image plus the log after it)
		gs.pitr_image(group, mut p)!
		return
	}
	ents := host.log_entries(group, p.last + 1, applied)!
	cfg := gs.group_cfg(group) or { XspGroup{} }
	seg := grp_pitr_segment(group, cfg.tenant, p.last + 1, applied, ents, heads)
	attribution := cx.mk_map([cx.mk_entry('actor', cx.mk_string('cx store-serve node ${gs.node}')),
		cx.mk_entry('authority', cx.mk_string('pitr')),
		cx.mk_entry('stream', cx.mk_string(group))])
	r := jrn_append([p.h, seg, attribution]) or {
		p.open = false
		return error('append to ${p.url} failed')
	}
	if is_err_value(r) {
		p.open = false
		p.known = false
		return error('append to ${p.url}: ${render_canonical(r)}')
	}
	p.last = applied
}

// pitr_cut answers the group's applied index and the head of every stream
// of its journal, read together under the apply's lock
fn (mut gs GroupServe) pitr_cut(group string) !(u64, []cx.Node) {
	mut gj := gs.journals[group] or { return error('no group ${group}') }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	h := gj.attach()!
	j, _, ok := jrn_get_open(h)
	if !ok {
		return error('group ${group}: journal closed')
	}
	applied := (jrn_store_get_alias(j.store_id, grp_applied_alias + group) or { '0' }).u64()
	return applied, grp_pitr_heads(h)
}

// grp_pitr_heads — [head stream= seq= hash=] for every stream of journal `h`
fn grp_pitr_heads(h cx.Node) []cx.Node {
	mut out := []cx.Node{}
	ss := jrn_streams([h]) or { return out }
	mut names := []string{}
	for n in grp_seq_items(ss) {
		if n.is_scalar_node() {
			names << n.string_value()
		}
	}
	names.sort()
	for name in names {
		e := jrn_head([h, store_str(name)]) or { continue }
		if !e.is_element() || e.element().name != 'entry' {
			continue
		}
		ee := e.element()
		out << cx.mk_element(cx.Element{
			name:  'head'
			attrs: [cx.Attribute{
				name:  'stream'
				value: cx.sv_of(name)
			}, cx.Attribute{
				name:  'seq'
				value: cx.sv_of(jrn_entry_attr(ee, 'seq'))
			}, cx.Attribute{
				name:  'hash'
				value: cx.sv_of(jrn_entry_attr(ee, 'hash'))
			}]
		})
	}
	return out
}

// grp_pitr_segment — the segment event: [pitr-segment group= tenant= first=
// last= [e i= t= k= d=<hex>]… [head stream= seq= hash=]…]
fn grp_pitr_segment(group string, tenant string, first u64, last u64, ents []GrpEntry, heads []cx.Node) cx.Node {
	mut items := []cx.Node{}
	for e in ents {
		items << cx.mk_element(cx.Element{
			name:  'e'
			attrs: [cx.Attribute{
				name:  'i'
				value: cx.sv_of('${e.index}')
			}, cx.Attribute{
				name:  't'
				value: cx.sv_of('${e.term}')
			}, cx.Attribute{
				name:  'k'
				value: cx.sv_of('${int(e.kind)}')
			}, cx.Attribute{
				name:  'd'
				value: cx.sv_of(e.data.hex())
			}]
		})
	}
	items << heads
	return cx.mk_element(cx.Element{
		name:  'pitr-segment'
		attrs: [cx.Attribute{
			name:  'group'
			value: cx.sv_of(group)
		}, cx.Attribute{
			name:  'tenant'
			value: cx.sv_of(tenant)
		}, cx.Attribute{
			name:  'first'
			value: cx.sv_of('${first}')
		}, cx.Attribute{
			name:  'last'
			value: cx.sv_of('${last}')
		}]
		items: items
	})
}

// grp_pitr_segment_of finds the [pitr-segment] in a backup journal entry
fn grp_pitr_segment_of(n cx.Node) ?cx.Element {
	if !n.is_element() {
		return none
	}
	e := n.element()
	if e.name == 'pitr-segment' {
		return *e
	}
	for it in e.items {
		if found := grp_pitr_segment_of(it) {
			return found
		}
	}
	return none
}

// grp_pitr_segment_last — the last index a backup's head entry holds (0 for none)
fn grp_pitr_segment_last(head cx.Node) u64 {
	if img := grp_pitr_image_of(head) {
		// an image's last piece stands for every entry through its index; an
		// earlier piece is an image a stopped leaseholder left unfinished
		return if img.attr('last') == 'true' { img.attr('index').u64() } else { 0 }
	}
	seg := grp_pitr_segment_of(head) or { return 0 }
	return seg.attr('last').u64()
}

// store_group_restore — `[$store:group-restore $backup $group $dest $at]`
// (§5.2 Backup and point-in-time restore)
fn store_group_restore(args []cx.Node) ?cx.Node {
	usage := 'E_ARG: group-restore expects ($backup-url $group $dest-store [at [head stream= seq=]…])'
	if args.len < 4 || !args[0].is_scalar_node() || !args[1].is_scalar_node() || !args[3].is_element() {
		return mk_err('cx-err:CXER0108', usage)
	}
	url := args[0].string_value()
	group := args[1].string_value()
	at := args[3].element()
	if url == '' || group == '' || at.name != 'at' {
		return mk_err('cx-err:CXER0108', usage)
	}
	mut want := map[string]i64{}
	for it in at.items {
		if it.is_element() && it.element().name == 'head' {
			he := it.element()
			s := he.attr('stream')
			want[if s == '' { jrn_default_stream } else { s }] = he.attr('seq').i64()
		}
	}
	if want.len == 0 || want.values().any(it < 1) {
		return mk_err('cx-err:CXER0108', usage)
	}
	dst, derr, dok := store_get_open(args[2])
	if !dok {
		return derr
	}
	if dst.read_only {
		return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${dst.url}')
	}
	existing := pc_list_keys(args[2], dst) or {
		return store_integrity_err(dst, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
	}
	if existing.len > 0 {
		return mk_err('cx-err:CXER1113', 'E_STORE_NOT_EMPTY: group-restore target ${dst.url} already holds ${existing.len} doc(s)')
	}
	bh := jrn_open([store_str(url), store_str(grp_pitr_tenant), cx.mk_map([
		cx.mk_entry('create', cx.mk_string('false')),
		cx.mk_entry('read-only', cx.mk_string('true')),
	])]) or { return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-restore: cannot open the backup ${url}') }
	if is_err_value(bh) {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-restore: cannot open the backup ${url}: ${render_canonical(bh)}')
	}
	segs := jrn_since([bh, cx.mk_int(1), store_str(group)]) or { jrn_empty() }
	if is_err_value(segs) {
		return segs
	}
	list := grp_seq_items(segs)
	mut gs := &GroupServe{}
	mut gj := &GroupJournal{
		group: group
		local: args[2]
	}
	mut tenant_set := false
	mut applied := u64(0)
	mut nentries := 0
	mut done := false
	// §5.2 An image plus the log after it: the backup's first whole image;
	// a head-set every stream of which is at or under its heads is met
	// stream by stream inside it
	mut img_heads := map[string]cx.Element{}
	for n in list {
		if im := grp_pitr_image_of(n) {
			if im.attr('last') == 'true' {
				img_heads = grp_restore_image_heads(im)
				break
			}
		}
	}
	mut under := img_heads.len > 0
	for s, w in want {
		ih := img_heads[s] or {
			under = false
			break
		}
		if w > ih.attr('seq').i64() {
			under = false
			break
		}
	}
	mut imaged := false
	for n in list {
		if im := grp_pitr_image_of(n) {
			if !tenant_set {
				gj = &GroupJournal{
					group:  group
					tenant: im.attr('tenant')
					local:  args[2]
				}
				gs.journals[group] = gj
				tenant_set = true
			}
			if imaged {
				continue // a later image: the segments go on from the first
			}
			hi := gj.attach() or { return grp_restore_err(err.msg()) }
			cnt := grp_restore_image(hi, im, want, under) or { return grp_restore_err(err.msg()) }
			nentries += cnt
			if im.attr('last') != 'true' {
				continue
			}
			imaged = true
			applied = im.attr('index').u64()
			hh := gj.attach() or { return grp_restore_err(err.msg()) }
			for s, he in grp_restore_image_heads(im) {
				if under && s in want {
					continue // the stream stopped at the head-set's seq
				}
				e := jrn_head([hh, store_str(s)]) or { cx.mk_empty_map() }
				is_entry := e.is_element() && e.element().name == 'entry'
				gseq := if is_entry { jrn_entry_attr(e.element(), 'seq') } else { '' }
				ghash := if is_entry { jrn_entry_attr(e.element(), 'hash') } else { '' }
				if gseq != he.attr('seq') || ghash != he.attr('hash') {
					return grp_restore_err('stream `${s}` after the image at index ${applied} is seq ${gseq} hash ${ghash}; the backup recorded seq ${he.attr('seq')} hash ${he.attr('hash')}')
				}
			}
			if under {
				for s, w in want {
					if grp_pitr_seq(hh, s) != w {
						return grp_restore_err('stream `${s}` reached seq ${grp_pitr_seq(hh, s)} in the image, not ${w}')
					}
				}
				done = true
				break
			}
			continue
		}
		seg := grp_pitr_segment_of(n) or { continue }
		if !tenant_set {
			gj = &GroupJournal{
				group:  group
				tenant: seg.attr('tenant')
				local:  args[2]
			}
			gs.journals[group] = gj
			tenant_set = true
		}
		last := seg.attr('last').u64()
		if last <= applied {
			continue
		}
		for it in seg.items {
			if !it.is_element() || it.element().name != 'e' {
				continue
			}
			ee := it.element()
			i := ee.attr('i').u64()
			if i <= applied {
				continue // a segment two leaseholders both wrote
			}
			if i != applied + 1 {
				return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-restore: the backup skips from index ${applied} to ${i}')
			}
			applied = i
			if ee.attr('k') != '0' {
				continue // a no-op or configuration entry: nothing to apply
			}
			data := hex.decode(ee.attr('d')) or {
				return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-restore: entry ${i} is not hex')
			}
			gs.apply(group, GrpEntry{
				index: i
				term:  ee.attr('t').u64()
				kind:  .data
				data:  data
			})
			nentries++
			// the head-set: every stream it names at its seq, none past it
			h := gj.attach() or { return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-restore: ${err.msg()}') }
			mut reached := true
			for s, want_seq in want {
				got := grp_pitr_seq(h, s)
				if got > want_seq {
					return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-restore: no log prefix meets the head-set: stream `${s}` passes seq ${want_seq} (at ${got}, index ${i}) before every stream it names reaches its own')
				}
				if got < want_seq {
					reached = false
				}
			}
			if reached {
				done = true
				break
			}
		}
		if done {
			break
		}
		// a whole segment applied: its streams' heads, byte for byte
		h := gj.attach() or { return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-restore: ${err.msg()}') }
		for it in seg.items {
			if it.is_element() && it.element().name == 'head' {
				he := it.element()
				s := he.attr('stream')
				e := jrn_head([h, store_str(s)]) or { cx.mk_empty_map() }
				is_entry := e.is_element() && e.element().name == 'entry'
				gseq := if is_entry { jrn_entry_attr(e.element(), 'seq') } else { '' }
				ghash := if is_entry { jrn_entry_attr(e.element(), 'hash') } else { '' }
				if gseq != he.attr('seq') || ghash != he.attr('hash') {
					return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-restore: stream `${s}` at index ${last} is seq ${gseq} hash ${ghash}; the backup recorded seq ${he.attr('seq')} hash ${he.attr('hash')}')
				}
			}
		}
	}
	if !done {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-restore: the backup of group ${group} ends at index ${applied} before the head-set')
	}
	h := gj.attach() or { return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-restore: ${err.msg()}') }
	v := jrn_verify([h]) or { cx.mk_empty_map() }
	vt := render_canonical(v)
	if !vt.contains("valid='true'") && !vt.contains('valid=true') {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-restore: the restored journal does not verify: ${vt}')
	}
	mut out := cx.Element{
		name:  'group-restored'
		attrs: [cx.Attribute{
			name:  'group'
			value: cx.sv_of(group)
		}, cx.Attribute{
			name:  'index'
			value: cx.sv_of('${applied}')
		}, cx.Attribute{
			name:  'entries'
			value: cx.sv_of('${nentries}')
		}]
	}
	out.items << grp_pitr_heads(h)
	return cx.mk_element(out)
}

// grp_seq_items — the items of a journal answer: a sequence's, or the one
// value itself
fn grp_seq_items(n cx.Node) []cx.Node {
	if n.is_element() {
		e := n.element()
		if e.name == code.seq_marker_name {
			return e.items.clone()
		}
		return [n]
	}
	if n.is_scalar_node() {
		return [n]
	}
	return []cx.Node{}
}

// grp_pitr_seq — the head seq of stream `s` of journal `h` (0 when empty)
fn grp_pitr_seq(h cx.Node, s string) i64 {
	e := jrn_head([h, store_str(s)]) or { return 0 }
	if !e.is_element() || e.element().name != 'entry' {
		return 0
	}
	return jrn_entry_attr(e.element(), 'seq').i64()
}

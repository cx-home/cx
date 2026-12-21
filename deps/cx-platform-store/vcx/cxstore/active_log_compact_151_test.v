module cxstore

import os
import crypto.sha256

// cx-platform-store#151 / #154 (RULING (OPERATOR) LOG-151 (a) item 3): the
// active log's refs / lineage record gets a COMPACT form, and a reader of
// both. A journal append's `L` record (its refs lines and lineage acts) names
// the same few addresses again and again — the entry doc's in its `D` line,
// both `N` lines, its `docs insert` act and both `aliases advance` acts: 13
// packed digests of 34 bytes for ~5 distinct ones, ~440 of the record's
// ~710 bytes on the cx-platform-connector#75 row. The compact record (a v5
// log, CXPKLOG5) writes each distinct 32-byte value once and every repeat as
// a 3-byte reference to it; unpacked, the record gives back exactly the same
// refs lines and acts (so the manifest, the sidecar, every address and hash
// are unchanged). A v4 log still opens and its records read as before; a
// binary that knows only v4 refuses a v5 log by its magic.

fn acm_addr(s string) string {
	return 'sha2-256:' + sha256.hexhash(s)
}

// acm_record — the refs lines and acts one journal append's flush makes, in
// the shape the store writes them (the #75 row's late append, read from its
// log): two docs, the entry alias and the head alias
fn acm_record(i int) (string, string) {
	entry := acm_addr('entry-${i}')
	root := acm_addr('root-${i}')
	payload := acm_addr('payload-${i}')
	proot := acm_addr('proot-${i}')
	ename := 'cx-journal/entry/tenant-1/s/t/x/${i}'
	hname := 'cx-journal/head/tenant-1/s/t/x'
	d1 := sha256.hexhash('d1-${i}')
	d2 := sha256.hexhash('d2-${i}')
	refs := 'D\t${root}\t${d1}\nD\t${entry}\t${d2}\nN\t${ename.bytes().hex()}\t${entry}\nN\t${hname.bytes().hex()}\t${entry}\n'
	lin := 'V\tdocs\tinsert\t${2 * i}\t${d1}\t0\t73\n${root}\nV\tdocs\tinsert\t${
		2 * i + 1}\t${d2}\t0\t73\n${entry}\nV\taliases\tadvance\t1:${2 * i}\t\t${ename.len}\t73\n${ename}${entry}\nV\taliases\tadvance\t${i}:${
		2 * i + 1}\t\t${hname.len}\t73\n${hname}${entry}\n${payload}${proot}\n'
	return refs, lin
}

fn acm_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_log_compact_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

// acm_lin_bodies — the bodies of the lineage records (`L`, or `C` once compact) of the log at `path`
fn acm_lin_bodies(path string) [][]u8 {
	d := os.read_bytes(path) or { panic(err) }
	mut at := pack_active_hdr2
	mut out := [][]u8{}
	for at + 8 <= d.len {
		kl := int(pack_active_get_u32(d, at))
		bl := int(pack_active_get_u32(d, at + 4))
		end := at + 8 + kl + bl
		if (kl == 0 && bl == 0) || end + 4 > d.len {
			break
		}
		if kl == 1 && (d[at + 8] == pack_active_lin_key || d[at + 8] == `C`) {
			out << d[at + 9..end].clone()
		}
		at = end + 4
	}
	return out
}

fn test_the_lineage_record_is_compact_151() {
	dir := acm_dir('short')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := open_pack_object_backend(dir)
	be.set_active_seal(1 << 20)
	mut v4 := 0
	for i in 0 .. 20 {
		refs, lin := acm_record(i)
		_ := be.put_object('[o i=${i}]'.bytes()) or { panic(err) }
		be.flush_with_refs_lin(refs, lin) or { panic(err) }
		v4 += pack_active_lin_record(refs, lin).len - 13
	}
	be.release()
	path := os.join_path(dir, pack_active_name)
	hdr := (os.read_bytes(path) or { panic(err) })[..8].bytestr()
	bodies := acm_lin_bodies(path)
	assert bodies.len == 20
	mut now := 0
	for b in bodies {
		now += b.len
	}
	println('LOG-151 (3): 20 lineage records ${v4} B in the v4 form, ${now} B as written (${hdr})')
	assert now * 10 <= v4 * 7, 'the lineage records take ${now} B, the v4 form ${v4} B: not compact (a repeated digest is written whole)'
	assert hdr == pack_active_magic5, 'a fresh log is ${hdr}, not the compact form'
}

// what the compact records give back at the replay is exactly what was
// appended: the same refs lines and lineage acts, in order
fn test_a_compact_log_replays_the_same_records_151() {
	dir := acm_dir('replay')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := open_pack_object_backend(dir)
	be.set_active_seal(1 << 20)
	mut want_refs := []string{}
	mut want_lin := []string{}
	for i in 0 .. 30 {
		refs, lin := acm_record(i)
		be.flush_with_refs_lin(refs, lin) or { panic(err) }
		want_refs << refs
		want_lin << lin
	}
	be.release()
	mut r := open_pack_object_backend(dir)
	r.set_active_seal(1 << 20)
	r.load_objects() or { panic(err) }
	got_refs, _ := r.active_refs_replayed()
	assert got_refs == want_refs
	lin, _, n := r.active_lin_state()
	assert n == 30
	assert lin == want_lin.join('')
	r.release()
}

// a v4 log (the form every store on disk holds today) still opens: its
// lineage records read as before, and the next appends to it stay readable
fn test_a_v4_log_still_replays_151() {
	dir := acm_dir('v4')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut d := pack_active_header(77, true)
	mut want_lin := []string{}
	mut want_refs := []string{}
	for i in 0 .. 5 {
		refs, lin := acm_record(i)
		d << pack_active_lin_record(refs, lin)
		want_refs << refs
		want_lin << lin
	}
	os.write_file_array(os.join_path(dir, pack_active_name), d) or { panic(err) }
	mut r := open_pack_object_backend(dir)
	r.set_active_seal(1 << 20)
	r.load_objects() or { panic(err) }
	got_refs, gen := r.active_refs_replayed()
	assert gen == 77
	assert got_refs == want_refs
	for i in 5 .. 8 {
		refs, lin := acm_record(i)
		r.flush_with_refs_lin(refs, lin) or { panic(err) }
		want_refs << refs
		want_lin << lin
	}
	r.release()
	mut r2 := open_pack_object_backend(dir)
	r2.set_active_seal(1 << 20)
	r2.load_objects() or { panic(err) }
	got2, _ := r2.active_refs_replayed()
	assert got2 == want_refs
	lin, _, _ := r2.active_lin_state()
	assert lin == want_lin.join('')
	r2.release()
}

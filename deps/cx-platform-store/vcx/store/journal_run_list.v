@[has_globals]
module store

// ── a stream's run list as a spine and chunks (cx-platform-store#224 S1) ────
//
// DESIGN-224 S1 (issuecomment-7880541359, scope issuecomment-7880652167): a seal
// decoded a stream's whole run list, appended its new rows and encoded it whole —
// O(runs) bytes a seal, and the list blob (the largest object a fold copies) grew
// with the stream.

__global (
	// READ (cx-platform-store#224 S1): the list rows the run-list writers decoded and
	// encoded (jrun_seal_list), and the rows every writer encoded into list blobs
	// (jrun_seal_list and the erase's reseal)
	g_jrun_list_rows_rw  = u64(0)
	g_jrun_list_rows_put = u64(0)
)

// JrunSpineRow — one chunk of a stream's run list: the first seq of its first run, the
// seqs it covers (to its last run's end), its rows, its last run's head and its address
pub struct JrunSpineRow {
pub:
	first_seq int
	count     int
	rows      int
	head      string
	key       string
}

// The list alias names a SPINE blob: one row a chunk. A chunk is a blob in the catalog's
// codec (jrun_cat_encode) of at most jrun_list_k rows, never changed once full; the last
// chunk (the tail) may hold fewer. A seal decodes and encodes the tail and the spine — at
// most K + runs/K rows — and the largest list object a fold copies is one chunk. A list in
// the catalog's form (P6, CXJRCAT1: every row in the aliased blob) still reads; a list of
// at most K rows is written in it (one blob, as before S1), and its stream's seal that takes
// it past K rows writes it in this form.
const jrun_spine_magic = 'CXJRSPN1'

// jrun_list_k — the most rows a chunk holds (DESIGN-224 S1: K = 256)
pub const jrun_list_k = 256

fn jrun_spine_encode(tenant string, stream string, rows []JrunSpineRow) string {
	mut b := []u8{cap: 32 + tenant.len + stream.len + rows.len * 160}
	b << jrun_spine_magic.bytes()
	jrn_run_put_str(mut b, tenant)
	jrn_run_put_str(mut b, stream)
	jrn_run_put_uv(mut b, u64(rows.len))
	for r in rows {
		jrn_run_put_uv(mut b, u64(r.first_seq))
		jrn_run_put_uv(mut b, u64(r.count))
		jrn_run_put_uv(mut b, u64(r.rows))
		jrn_run_put_str(mut b, r.head)
		jrn_run_put_str(mut b, r.key)
	}
	return b.bytestr()
}

// JrunList — a stream's list as its alias names it: a spine (`spined`), or a list in the
// catalog's form (its rows all in `flat`)
struct JrunList {
	spined bool
	tenant string
	stream string
	spine  []JrunSpineRow
	flat   []JrunSealed
}

fn jrun_spine_decode(raw string) !JrunList {
	mut rd := JrnRunReader{
		b:  raw.bytes()
		at: jrun_spine_magic.len
	}
	tenant := rd.text()!
	stream := rd.text()!
	n := rd.int_('spine length')!
	mut out := []JrunSpineRow{cap: n}
	for _ in 0 .. n {
		first := rd.int_('first seq')!
		count := rd.int_('count')!
		rows := rd.int_('rows')!
		head := rd.text()!
		key := rd.text()!
		out << JrunSpineRow{
			first_seq: first
			count:     count
			rows:      rows
			head:      head
			key:       key
		}
	}
	if rd.at != rd.b.len {
		return error('journal run: the run list spine has ${rd.b.len - rd.at} trailing bytes')
	}
	return JrunList{
		spined: true
		tenant: tenant
		stream: stream
		spine:  out
	}
}

// jrun_list_open — the list blob `key` names ('' none: an empty list)
fn jrun_list_open(ms &MemStore, key string) !JrunList {
	if key == '' {
		return JrunList{}
	}
	raw := store_get_blob_local_view(ms, key)!
	if raw.len >= jrun_spine_magic.len && raw[..jrun_spine_magic.len] == jrun_spine_magic {
		return jrun_spine_decode(raw)!
	}
	flat := jrun_cat_decode(raw)!
	return JrunList{
		tenant: if flat.len > 0 { flat[0].tenant } else { '' }
		stream: if flat.len > 0 { flat[0].stream } else { '' }
		flat:   flat
	}
}

// jrun_list_open_once — jrun_list_open for a read made once (op-lock held: the page cache
// lets the blob go after it)
fn jrun_list_open_once(mut ms MemStore, key string) !JrunList {
	hx := jrun_uncached(ms, key)
	defer {
		jrun_cache_drop(mut ms, hx)
	}
	return jrun_list_open(ms, key)!
}

// jrun_chunk_rows — the rows of chunk `key`
fn jrun_chunk_rows(ms &MemStore, key string) ![]JrunSealed {
	return jrun_cat_decode(store_get_blob_local_view(ms, key)!)!
}

fn jrun_chunk_rows_once(mut ms MemStore, key string) ![]JrunSealed {
	hx := jrun_uncached(ms, key)
	defer {
		jrun_cache_drop(mut ms, hx)
	}
	return jrun_chunk_rows(ms, key)!
}

// jrun_spine_at — the index of the chunk that holds `seq`: the last whose first seq is
// <= seq (-1: seq is before every chunk)
fn jrun_spine_at(sp []JrunSpineRow, seq int) int {
	mut lo := 0
	mut hi := sp.len
	for lo < hi {
		mid := (lo + hi) / 2
		if sp[mid].first_seq <= seq {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo - 1
}

// span — the first and the last seq the list's runs hold (0, 0: none)
fn (l &JrunList) span() (int, int) {
	if l.spined {
		if l.spine.len == 0 {
			return 0, 0
		}
		e := l.spine.last()
		return l.spine[0].first_seq, e.first_seq + e.count - 1
	}
	if l.flat.len == 0 {
		return 0, 0
	}
	e := l.flat.last()
	return l.flat[0].first_seq, e.first_seq + e.count - 1
}

// last_head — the head hash of the list's last run ('' none)
fn (l &JrunList) last_head() string {
	if l.spined {
		return if l.spine.len > 0 { l.spine.last().head } else { '' }
	}
	return if l.flat.len > 0 { l.flat.last().head } else { '' }
}

// jrun_list_rows — the stream's sealed runs, seq order (none: no list): every chunk read
// (a READ for the scans that look at every run: the miss probe, tools, tests)
fn jrun_list_rows(ms &MemStore, key string) ![]JrunSealed {
	l := jrun_list_open(ms, key)!
	if !l.spined {
		return l.flat
	}
	mut out := []JrunSealed{}
	for c in l.spine {
		out << jrun_chunk_rows(ms, c.key)!
	}
	return out
}

// jrun_list_rows_from — the stream's sealed runs from the chunk that holds `seq` (the first
// chunk when seq is before them) to the list's end, and the index of that chunk (a list in
// the catalog's form: all its rows, index 0). Op-lock held; a read made once.
fn jrun_list_rows_from(mut ms MemStore, l &JrunList, seq int) !([]JrunSealed, int) {
	if !l.spined {
		return l.flat, 0
	}
	mut at := jrun_spine_at(l.spine, seq)
	if at < 0 {
		at = 0
	}
	mut out := []JrunSealed{}
	for c in l.spine[at..] {
		out << jrun_chunk_rows_once(mut ms, c.key)!
	}
	return out, at
}

// jrun_spine_row — the spine's row of chunk `key` holding `rows`
fn jrun_spine_row(rows []JrunSealed, key string) JrunSpineRow {
	f := rows[0]
	e := rows.last()
	return JrunSpineRow{
		first_seq: f.first_seq
		count:     e.first_seq + e.count - f.first_seq
		rows:      rows.len
		head:      e.head
		key:       key
	}
}

// jrun_chunks_put — `rows` put as chunks of at most K rows, their spine rows added to `spine`
fn jrun_chunks_put(mut ms MemStore, rows []JrunSealed, mut spine []JrunSpineRow) ! {
	mut i := 0
	for i < rows.len {
		e := if i + jrun_list_k < rows.len { i + jrun_list_k } else { rows.len }
		part := rows[i..e]
		key := store_put_blob_local(mut ms, jrun_cat_encode(part))!
		g_jrun_list_rows_rw += u64(part.len)
		g_jrun_list_rows_put += u64(part.len)
		spine << jrun_spine_row(part, key)
		i = e
	}
}

// jrun_list_cut — `rows` (seq order) up to `cut`: the rows that end before it, and the row
// that holds it ended at cut - 1 (P3's rule: the later run holds the seqs it overlaps)
fn jrun_list_cut(ms &MemStore, rows []JrunSealed, cut int) ![]JrunSealed {
	mut out := []JrunSealed{}
	for p in rows {
		if p.first_seq + p.count <= cut {
			out << p
			continue
		}
		if p.first_seq < cut {
			run := jrun_sealed_read(ms, p.key)!
			out << JrunSealed{
				...p
				count: cut - p.first_seq
				head:  run.frames[cut - 1 - p.first_seq].hash
			}
		}
		break
	}
	return out
}

// jrun_list_commit — the spine of `tenant`/`stream` put and its list alias moved to it; the
// list blob it supersedes (`old`) and the chunks in `gone` the new spine does not name are
// deleted in the same commit (op-lock held)
fn jrun_list_commit(mut ms MemStore, name string, old string, tenant string, stream string, spine []JrunSpineRow, gone []string) ! {
	g_jrun_list_rows_rw += u64(spine.len)
	g_jrun_list_rows_put += u64(spine.len)
	key := store_put_blob_local(mut ms, jrun_spine_encode(tenant, stream, spine))!
	store_alias_set_local(mut ms, name, key)
	// (blobs are content-addressed: a list of K rows in the catalog's form is the same blob
	// as the first chunk the seal that passes K writes — a key the new spine names stays)
	mut kept := map[string]bool{}
	for c in spine {
		kept[c.key] = true
	}
	kept[key] = true
	if old != '' && old !in kept {
		store_delete_local(mut ms, old)
	}
	for g in gone {
		if g !in kept {
			store_delete_local(mut ms, g)
		}
	}
}

// jrun_seal_list — the stream's list written (op-lock held, in the seal's commit): the
// chunks before the first new row's seq stand; the chunk that holds it (or the tail, when
// it is not full) is read, cut there and written again with the new rows after it, in
// chunks of K; the spine is written and the list alias moved to it. `whole`: the rows are
// all of the stream's sealed runs — every chunk is written again.
pub fn jrun_seal_list(mut ms MemStore, l JrunListOut) ! {
	if l.rows.len == 0 {
		return
	}
	name := jrun_list_alias(l.tenant, l.stream)
	old := store_alias(ms, name) or { '' }
	mut spine := []JrunSpineRow{}
	mut gone := []string{}
	mut lead := []JrunSealed{} // the kept rows of the chunk the new rows join
	mut spined := false
	if old != '' {
		lst := jrun_list_open_once(mut ms, old)!
		spined = lst.spined
		if !lst.spined {
			// the catalog's form (at most K rows since S1): its rows read
			g_jrun_list_rows_rw += u64(lst.flat.len)
			if !l.whole {
				lead = jrun_list_cut(ms, lst.flat, l.rows[0].first_seq)!
			}
		} else {
			g_jrun_list_rows_rw += u64(lst.spine.len)
			at := if l.whole { -1 } else { jrun_spine_at(lst.spine, l.rows[0].first_seq) }
			if at >= 0 {
				cut := l.rows[0].first_seq
				c := lst.spine[at]
				if cut >= c.first_seq + c.count && c.rows >= jrun_list_k {
					// after a full chunk: it stands, the new rows start a chunk
					spine << lst.spine[..at + 1]
				} else {
					spine << lst.spine[..at]
					crows := jrun_chunk_rows_once(mut ms, c.key)!
					g_jrun_list_rows_rw += u64(crows.len)
					lead = jrun_list_cut(ms, crows, cut)!
					gone << c.key
				}
				for d in lst.spine[at + 1..] {
					gone << d.key
				}
			} else {
				for d in lst.spine {
					gone << d.key
				}
			}
		}
	}
	if lead.len > 0 {
		lead << l.rows
	}
	rows := if lead.len > 0 { lead } else { l.rows }
	if !spined && rows.len <= jrun_list_k {
		// a list of at most K rows stays one blob in the catalog's form (no spine: a
		// short stream's seal commit is the size it was before S1)
		g_jrun_list_rows_rw += u64(rows.len)
		g_jrun_list_rows_put += u64(rows.len)
		key := store_put_blob_local(mut ms, jrun_cat_encode(rows))!
		store_alias_set_local(mut ms, name, key)
		if old != '' && old != key {
			store_delete_local(mut ms, old)
		}
		return
	}
	jrun_chunks_put(mut ms, rows, mut spine)!
	jrun_list_commit(mut ms, name, old, l.tenant, l.stream, spine, gone)!
}

// JrunLoadSpine — a directory load's view of a stream's spine: `at` the first chunk whose
// rows the stream's `runs` hold
struct JrunLoadSpine {
mut:
	spine []JrunSpineRow
	at    int
}

// jrun_load_spine_before — the chunks from the one holding `seq` to the first chunk read,
// their rows put in front of the stream's runs (a directory load; op-lock held). A chunk
// that cannot be read leaves the runs as they are (the record then reads as not held).
fn jrun_load_spine_before(mut ms MemStore, mut st JrnRunStream, mut ls JrunLoadSpine, seq int) {
	mut from := jrun_spine_at(ls.spine, seq)
	if from < 0 {
		from = 0
	}
	if from >= ls.at {
		return
	}
	mut front := []&JrnRunRef{}
	for c in ls.spine[from..ls.at] {
		rows := jrun_chunk_rows_once(mut ms, c.key) or { return }
		for r in rows {
			front << &JrnRunRef{
				first_seq: r.first_seq
				count:     r.count
				head:      r.head
				sealed:    r.key
			}
		}
	}
	front << st.runs
	st.runs = front
	ls.at = from
}

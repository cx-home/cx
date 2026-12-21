module store

import code { caps_set_all }
import cxstore
import cx
import os

// store_lineage_log_test.v — the active log carries the lineage acts
// (cx-platform-store#25; RULED: ST25-3; store.md §10.1, "The active log
// carries the lineage acts"; xsp_store_profile.md §5.2, durable lineage).
//
// Pinned from the spec, through the real open, put, seal and close paths:
//   1. a put is one write: its act rides its log append (a record keyed `L`
//      holding its refs lines and its act records in the sidecar's form), the
//      sidecar is not appended to, and the log is a CXPKLOG4 log (CXPKLOG5 since LOG-151 (3));
//   2. a reopen reads the log's acts after the sidecar's and trusts them
//      (the epoch survives, the act sequence is whole);
//   3. a seal appends the log's acts and a `W <gen> <n>` record to the
//      sidecar, and the fresh log holds none;
//   4. a crash between the seal's sidecar append and the log's reset applies
//      no act twice;
//   5. a seal an open finishes appends its acts once, even when it runs again;
//   6. a CXPKLOG3 log still opens and its commits append to the sidecar until
//      the next reset writes a CXPKLOG4 log (CXPKLOG5 since LOG-151 (3));
//   7. an act and its state are one record: a torn log tail loses both, and
//      the lineage is still trusted;
//   8. a flush scope's acts ride its one log append, in staging order.

fn ll_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn ll_open(dir string) cx.Node {
	caps_set_all()
	return store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
}

fn ll_ms(n cx.Node) &MemStore {
	id := store_handle_of(n) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

fn ll_put(h cx.Node, text string) string {
	r := ll_call('store-put-doc-text', [h, store_str(text)])
	if r.is_scalar_node() {
		return cx.scalar_value_str_public(r.scalar_node().value)
	}
	panic('put did not return a hash: ${r}')
}

fn ll_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_lineage_log_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	return d
}

fn ll_u32(d []u8, at int) int {
	return int((u32(d[at]) << 24) | (u32(d[at + 1]) << 16) | (u32(d[at + 2]) << 8) | u32(d[at + 3]))
}

// LlLog — a log file read the way store.md §10.1 frames it: an 8-byte magic
// and an 8-byte generation, then [u32 key-len][u32 blob-len][key][blob][u32 crc].
struct LlLog {
	magic string
	gen   u64
	lins  []string // the lineage records' act text, unpacked, in order
	objs  int
}

fn ll_log(path string) LlLog {
	d := os.read_bytes(path) or { panic('log ${path}: ${err.msg()}') }
	assert d.len >= 16, 'a log has its 16-byte header'
	gen := (u64(ll_u32(d, 8)) << 32) | u64(u32(ll_u32(d, 12)))
	mut lins := []string{}
	mut objs := 0
	mut at := 16
	for at + 8 <= d.len {
		klen := ll_u32(d, at)
		blen := ll_u32(d, at + 4)
		end := at + 8 + klen + blen
		assert end + 4 <= d.len, 'a whole record'
		if klen == 1 && (d[at + 8] == `L` || d[at + 8] == `C`) {
			// the commit's refs lines (a u32 length, then them), then its acts;
			// `C`: compact (cx-platform-store#151 LOG-151 (3))
			_, acts := cxstore.active_lineage_record(d[at + 8], d[at + 9..end]) or {
				panic('a lineage record unpacks: ${err.msg()}')
			}
			lins << acts
		} else if klen > 0 {
			objs++
		}
		at = end + 4
	}
	return LlLog{
		magic: d[..8].bytestr()
		gen:   gen
		lins:  lins
		objs:  objs
	}
}

fn ll_acts_text(ms &MemStore, from int, to int) string {
	mut sb := []string{}
	for i in from .. to {
		sb << store_lineage_act_record(store_adv_at(ms, i))
	}
	return sb.join('')
}

fn ll_side(dir string) string {
	return os.join_path(dir, store_lineage_name)
}

fn ll_logp(dir string) string {
	return os.join_path(dir, '.cxpack-active')
}

fn test_a_put_is_one_write_its_act_rides_the_log_append() {
	// the classic log form (a fresh CXPKLOG5) is this case's subject: it runs
	// with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1; a log a lane-on store creates is v6)
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	dir := ll_dir('one')
	defer {
		os.rmdir_all(dir) or {}
	}
	h := ll_open(dir)
	ms := ll_ms(h)
	assert ms.backend == 'cxpack' && ms.lineage_active
	size0 := os.file_size(ll_side(dir))
	mut hashes := []string{}
	for i in 0 .. 5 {
		hashes << ll_put(h, '[doc n=${i}]')
	}
	ll_call('store-set-alias', [h, store_str('tag'), store_str(hashes[0])])
	assert os.file_size(ll_side(dir)) == size0, 'a commit appends nothing to the sidecar'
	lg := ll_log(ll_logp(dir))
	assert lg.magic == 'CXPKLOG5', 'the log is a CXPKLOG5 log (${lg.magic})'
	assert lg.lins.len == 6, 'one lineage record per commit (${lg.lins.len})'
	assert store_adv_len(ms) == 6
	for i in 0 .. 6 {
		assert lg.lins[i] == ll_acts_text(ms, i, i + 1), 'commit ${i}: its record holds its act in the sidecar form'
	}
	ll_call('store-close', [h])
}

fn test_a_reopen_reads_the_logs_acts_after_the_sidecar() {
	dir := ll_dir('reopen')
	defer {
		os.rmdir_all(dir) or {}
	}
	h := ll_open(dir)
	ms := ll_ms(h)
	mut hashes := []string{}
	for i in 0 .. 4 {
		hashes << ll_put(h, '[doc n=${i}]')
	}
	ll_call('store-set-alias', [h, store_str('tag'), store_str(hashes[1])])
	ll_call('store-delete-doc', [h, store_str(hashes[2])])
	boot := ms.feed_boot
	acts := ll_acts_text(ms, 0, store_adv_len(ms))
	size0 := os.file_size(ll_side(dir))
	ll_call('store-close', [h])

	h2 := ll_open(dir)
	ms2 := ll_ms(h2)
	assert ms2.feed_boot == boot, 'the sidecar and the log read back as one trusted lineage'
	assert ll_acts_text(ms2, 0, store_adv_len(ms2)) == acts, 'the same acts, in order'
	assert store_adv_head(ms2, 'docs') == 5
	assert store_adv_head(ms2, 'aliases/tag') == 1
	ll_put(h2, '[doc n=9]')
	assert store_adv_head(ms2, 'docs') == 6, 'a post-restart act continues the stream'
	assert os.file_size(ll_side(dir)) == size0
	ll_call('store-close', [h2])
	h3 := ll_open(dir)
	ms3 := ll_ms(h3)
	assert ms3.feed_boot == boot
	assert store_adv_head(ms3, 'docs') == 6
	ll_call('store-close', [h3])
}

fn test_a_seal_appends_the_acts_and_its_w_record_to_the_sidecar() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	dir := ll_dir('seal')
	defer {
		os.rmdir_all(dir) or {}
	}
	h := ll_open(dir)
	mut ms := ll_ms(h)
	for i in 0 .. 4 {
		ll_put(h, '[doc n=${i}]')
	}
	boot := ms.feed_boot
	gen := ll_log(ll_logp(dir)).gen
	acts := ll_acts_text(ms, 0, 4)
	store_lock_enter(mut ms)
	store_cxpack_seal_log(mut ms) or { panic('seal: ${err.msg()}') }
	store_lock_exit(mut ms)
	side := os.read_file(ll_side(dir)) or { panic('sidecar') }
	assert side.ends_with(acts + 'W\t${gen:016x}\t4\n'), 'the seal appends the log acts, then its W record: ${side}'
	lg := ll_log(ll_logp(dir))
	assert lg.gen != gen && lg.lins.len == 0 && lg.magic == 'CXPKLOG5', 'the reset log holds no act'
	ll_put(h, '[doc n=4]')
	assert ll_log(ll_logp(dir)).lins.len == 1
	ll_call('store-close', [h])
	h2 := ll_open(dir)
	ms2 := ll_ms(h2)
	assert ms2.feed_boot == boot
	assert store_adv_len(ms2) == 5, 'every act once (${store_adv_len(ms2)})'
	assert store_adv_head(ms2, 'docs') == 5
	ll_call('store-close', [h2])
}

fn test_a_crash_between_the_seal_and_the_reset_applies_no_act_twice() {
	dir := ll_dir('crash')
	defer {
		os.rmdir_all(dir) or {}
	}
	h := ll_open(dir)
	mut ms := ll_ms(h)
	for i in 0 .. 3 {
		ll_put(h, '[doc n=${i}]')
	}
	boot := ms.feed_boot
	before := os.read_bytes(ll_logp(dir)) or { panic('log') }
	store_lock_enter(mut ms)
	store_cxpack_seal_log(mut ms) or { panic('seal: ${err.msg()}') }
	store_lock_exit(mut ms)
	ll_call('store-close', [h])
	// the kill came after the seal's sidecar append and manifest append, and
	// before the log's reset: the old log is still the active log
	os.write_file_array(ll_logp(dir), before) or { panic('restore') }
	h2 := ll_open(dir)
	ms2 := ll_ms(h2)
	assert ms2.feed_boot == boot, 'the W record names the acts the sidecar holds: no reseed'
	assert store_adv_len(ms2) == 3, 'no act applied twice (${store_adv_len(ms2)})'
	ll_put(h2, '[doc n=3]')
	assert store_adv_head(ms2, 'docs') == 4
	ll_call('store-close', [h2])
	h3 := ll_open(dir)
	ms3 := ll_ms(h3)
	assert ms3.feed_boot == boot
	assert store_adv_len(ms3) == 4
	ll_call('store-close', [h3])
}

fn test_a_seal_an_open_finishes_appends_its_acts_once() {
	dir := ll_dir('finish')
	defer {
		os.rmdir_all(dir) or {}
	}
	h := ll_open(dir)
	ms := ll_ms(h)
	for i in 0 .. 3 {
		ll_put(h, '[doc n=${i}]')
	}
	boot := ms.feed_boot
	ll_call('store-close', [h])
	// a rotation a kill cut short: the full log is the sealing log
	sealing := os.join_path(dir, '.cxpack-sealing')
	os.mv(ll_logp(dir), sealing) or { panic('rotate') }
	s0 := os.read_bytes(sealing) or { panic('sealing') }
	h2 := ll_open(dir)
	ms2 := ll_ms(h2)
	assert !os.exists(sealing), 'the open finished the seal'
	assert ms2.feed_boot == boot
	assert store_adv_len(ms2) == 3
	side1 := os.read_file(ll_side(dir)) or { panic('sidecar') }
	assert side1.ends_with(ll_acts_text(ms2, 0, 3) + 'W\t${ll_log_gen(s0):016x}\t3\n')
	ll_call('store-close', [h2])
	// a kill after the sidecar append and before the sealing log's removal
	os.write_file_array(sealing, s0) or { panic('restore') }
	h3 := ll_open(dir)
	ms3 := ll_ms(h3)
	assert (os.read_file(ll_side(dir)) or { '' }) == side1, 'the finish appends nothing the sidecar holds'
	assert ms3.feed_boot == boot
	assert store_adv_len(ms3) == 3
	ll_call('store-close', [h3])
}

fn ll_log_gen(d []u8) u64 {
	return (u64(ll_u32(d, 8)) << 32) | u64(u32(ll_u32(d, 12)))
}

fn test_a_cxpklog3_log_still_opens_and_its_acts_go_to_the_sidecar_until_the_reset() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	dir := ll_dir('v3')
	defer {
		os.rmdir_all(dir) or {}
	}
	h := ll_open(dir)
	mut ms := ll_ms(h)
	ll_put(h, '[doc n=0]')
	ll_put(h, '[doc n=1]')
	store_lock_enter(mut ms)
	store_cxpack_seal_log(mut ms) or { panic('seal: ${err.msg()}') }
	store_lock_exit(mut ms)
	boot := ms.feed_boot
	ll_call('store-close', [h])
	// the store as an engine before CXPKLOG4 left it: an empty v3 log
	mut d := os.read_bytes(ll_logp(dir)) or { panic('log') }
	for i, c in 'CXPKLOG3'.bytes() {
		d[i] = c
	}
	os.write_file_array(ll_logp(dir), d) or { panic('v3') }
	h2 := ll_open(dir)
	mut ms2 := ll_ms(h2)
	assert ms2.feed_boot == boot
	assert !store_lineage_rides_log(ms2), 'a v3 log takes no lineage record'
	size0 := os.file_size(ll_side(dir))
	ll_put(h2, '[doc n=2]')
	assert os.file_size(ll_side(dir)) > size0, 'the act goes to the sidecar'
	lg := ll_log(ll_logp(dir))
	assert lg.magic == 'CXPKLOG3' && lg.lins.len == 0
	ll_call('store-close', [h2])
	h3 := ll_open(dir)
	mut ms3 := ll_ms(h3)
	assert ms3.feed_boot == boot
	assert store_adv_len(ms3) == 3
	store_lock_enter(mut ms3)
	store_cxpack_seal_log(mut ms3) or { panic('seal: ${err.msg()}') }
	store_lock_exit(mut ms3)
	assert ll_log(ll_logp(dir)).magic == 'CXPKLOG5', 'the reset writes a CXPKLOG5 log (LOG-151 (3))'
	size1 := os.file_size(ll_side(dir))
	ll_put(h3, '[doc n=3]')
	assert os.file_size(ll_side(dir)) == size1, 'now the act rides the log'
	assert ll_log(ll_logp(dir)).lins.len == 1
	ll_call('store-close', [h3])
	h4 := ll_open(dir)
	ms4 := ll_ms(h4)
	assert ms4.feed_boot == boot
	assert store_adv_len(ms4) == 4
	ll_call('store-close', [h4])
}

fn test_a_torn_log_tail_loses_the_put_and_its_act_together() {
	dir := ll_dir('torn')
	defer {
		os.rmdir_all(dir) or {}
	}
	h := ll_open(dir)
	ms := ll_ms(h)
	ll_put(h, '[doc n=0]')
	ll_put(h, '[doc n=1]')
	ll_put(h, '[doc n=2]')
	boot := ms.feed_boot
	ll_call('store-close', [h])
	d := os.read_bytes(ll_logp(dir)) or { panic('log') }
	os.write_file_array(ll_logp(dir), d[..d.len - 3]) or { panic('tear') }
	h2 := ll_open(dir)
	ms2 := ll_ms(h2)
	assert store_root_count(ms2) == 2, 'the torn append was the third put'
	assert ms2.feed_boot == boot, 'its act went with it: the lineage still matches the state'
	assert store_adv_head(ms2, 'docs') == 2
	ll_call('store-close', [h2])
}

fn test_a_flush_scopes_acts_ride_its_one_log_append_in_staging_order() {
	dir := ll_dir('scope')
	defer {
		os.rmdir_all(dir) or {}
	}
	h := ll_open(dir)
	mut ms := ll_ms(h)
	ll_put(h, '[doc n=0]')
	size0 := os.file_size(ll_side(dir))
	n0 := ll_log(ll_logp(dir)).lins.len
	store_flush_hold(mut ms)
	mut hashes := []string{}
	for i in 1 .. 6 {
		hashes << ll_put(h, '[doc n=${i}]')
	}
	ll_call('store-set-alias', [h, store_str('tag'), store_str(hashes[0])])
	assert ms.lineage_pend.len == 6
	store_flush_release(mut ms) or { panic('release: ${err}') }
	assert ms.lineage_pend.len == 0
	assert os.file_size(ll_side(dir)) == size0, 'no sidecar append'
	lg := ll_log(ll_logp(dir))
	assert lg.lins.len == n0 + 1, 'the scope is one lineage record'
	assert lg.lins[n0] == ll_acts_text(ms, 1, 7), 'its acts, in staging order'
	boot := ms.feed_boot
	ll_call('store-close', [h])
	h2 := ll_open(dir)
	ms2 := ll_ms(h2)
	assert ms2.feed_boot == boot
	assert store_adv_head(ms2, 'docs') == 6
	assert store_adv_head(ms2, 'aliases/tag') == 1
	ll_call('store-close', [h2])
}

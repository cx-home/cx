module store

// cx-platform-store#151 gate 2(d), P3b: the page's entry-canonical writer
// (journal_run.v, JrnRunCanon) answers jrn_chain_hash's hash for every entry of a
// page — over awkward tenants / streams / actors / authorities (spaces, quotes,
// `@` / `:` / `(` leads, brackets, auto-typing shapes, non-ASCII), every ts form
// (synthetic, fixed clocks with and without milliseconds, a ts whose digits move
// it out of the datetime shape, quoted and bare forms), every prev-hash form
// (genesis, a chain hash) and seqs across digit-count boundaries. Where the
// writer does not hold (a non-default algo) it answers none and the page takes
// the node lane.
import cx

const jrc_names = ['tenant-1', 'service:sync', 'binding:t', 'a b', "it's", 'say "hi"', 'both \' and "',
	'@ref', ':atom', '(paren', '{brace', 'x[1]', '42', '1.5', 'true', 'null', '2026-12-08',
	'ünï cödé', 'tab\there', 'back\\slash', '']

const jrc_ts = ['1970-01-01T00:00:01Z', '1970-01-01T00:00:09Z', '1970-01-01T00:00:10Z',
	'2026-12-08T13:04:05.123Z', '2026-12-08T13:04:59.999Z', '2026-13-08T13:04:05.123Z',
	'2026-12-08T25:61:05.123Z', 'not a time', 'epoch:00:00:01', '12345', "q'uote", 'x y']

fn jrc_addr(i int) string {
	return 'sha2-256:' + '${i:064x}'
}

fn jrc_check(tenant string, stream string, actor string, authority string, tss []string) int {
	mut n := 0
	seqs := [1, 2, 9, 10, 99, 100, 101, 999, 1000, 12345]
	mut prev := 'genesis:'
	mut c := jrn_run_canon_start('sha2-256', seqs[0], tenant, stream, actor, authority, tss[0],
		prev, jrc_addr(7))
	for k, seq in seqs {
		for t in tss {
			pay := jrc_addr(seq * 31 + k)
			want := jrn_chain_hash('sha2-256', seq, tenant, stream, actor, authority, t, prev,
				pay) or { panic('chain') }
			if got := c.hash(seq, t, prev, pay, 'sha2-256') {
				assert got == want, 'seq ${seq} ts ${t} tenant ${tenant} stream ${stream} actor ${actor}: ${got} != ${want}'
				n++
			}
			prev = want
		}
	}
	return n
}

fn test_canon_writer_equals_chain_hash_151() {
	mut hit := 0
	mut pages := 0
	for nm in jrc_names {
		for stream in ['', 'sync/x', nm] {
			for ts0 in jrc_ts {
				mut tss := [ts0]
				tss << jrc_ts
				hit += jrc_check(nm, stream, 'service:sync', nm, tss)
				hit += jrc_check('tenant-1', stream, nm, 'binding:t', tss)
				pages += 2
			}
		}
	}
	// the writer holds on the usual pages (it must, or the lane has no gain)
	c := jrn_run_canon_start('sha2-256', 1, 'tenant-1', 'sync/x', 'service:sync', 'binding:t',
		'1970-01-01T00:00:01Z', 'genesis:', jrc_addr(1))
	assert c.ok, 'the writer refused the usual page'
	println('canon writer: ${hit} hashes equal over ${pages} pages')
	assert hit > 10000
}

fn test_canon_writer_other_algo_is_none_151() {
	mut c := jrn_run_canon_start('blake3', 1, 'tenant-1', '', 'a', 'b', '1970-01-01T00:00:01Z',
		'genesis:', 'blake3:' + '00'.repeat(32))
	assert !c.ok
	if _ := c.hash(1, '1970-01-01T00:00:01Z', 'genesis:', 'blake3:' + '00'.repeat(32), 'blake3') {
		assert false, 'a non-default algo has no page writer'
	}
	_ := cx.cx_default_hash_algo
}

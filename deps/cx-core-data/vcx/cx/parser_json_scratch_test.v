module cx

import math

// parser_json_scratch_test.v — the strict JSON parser's pooled scratch
// (parser_json_scratch.v; cx-private#1869 / #1910).

const sc_opts = JsonParseOpts{
	max_depth: 64
}

// a parse returns its scratch to the pool, success or refusal, and the next
// parse takes it back (the pool does not grow by one per parse)
fn test_scratch_is_returned_and_reused() {
	n0 := json_scratch_pool_len()
	_ := json_parse_strict_value('{"a": [1, 2, {"b": "c"}], "d": null}', sc_opts) or {
		assert false, err.msg()
		return
	}
	n1 := json_scratch_pool_len()
	assert n1 >= 1
	expect1 := if n0 > 0 { n0 } else { 1 }
	assert n1 == expect1
	_ := json_parse_strict_value('{"a": 1, "e": [true, false]}', sc_opts) or {
		assert false, err.msg()
		return
	}
	assert json_scratch_pool_len() == n1
	// a refusal mid-document leaves partial items on the stacks: released too
	json_parse_strict_value('{"a": [1, 2, ', sc_opts) or {
		assert json_scratch_pool_len() == n1
		return
	}
	assert false, 'a truncated document parsed'
}

// the parsed values are the document's, not the previous parse's — the
// stacks are trimmed per parse and the result arrays are exactly sized
fn test_scratch_reuse_yields_fresh_values() {
	a := json_parse_strict_value('[1, 2, 3, 4, 5, 6, 7, 8]', sc_opts) or {
		assert false, err.msg()
		return
	}
	assert a.element().items.len == 8
	b := json_parse_strict_value('{"x": [9]}', sc_opts) or {
		assert false, err.msg()
		return
	}
	m := b.map_node()
	assert m.entries().len == 1
	assert m.entries()[0].key_value.string_value() == 'x'
	items := m.entries()[0].value.element().items
	assert items.len == 1
	assert items[0].scalar_value().int_value() == 9
	assert a.element().items[7].scalar_value().int_value() == 8
}

// the key-intern map is kept across parses: two documents with the same key
// share one string
fn test_scratch_keeps_interned_keys_across_parses() {
	k1 := json_parse_strict_value('{"shared-key": 1}', sc_opts) or {
		assert false, err.msg()
		return
	}
	k2 := json_parse_strict_value('{"shared-key": 2}', sc_opts) or {
		assert false, err.msg()
		return
	}
	s1 := k1.map_node().entries()[0].key_value.string_value()
	s2 := k2.map_node().entries()[0].key_value.string_value()
	assert s1 == 'shared-key'
	assert s2 == 'shared-key'
	assert voidptr(s1.str) == voidptr(s2.str)
}

// a scratch whose intern map filled past json_scratch_max_keys is dropped at
// release, so a document-shaped key space cannot pin the pool's memory
fn test_scratch_with_a_wide_key_space_is_dropped() {
	mut sb := []string{cap: json_scratch_max_keys + 8}
	for i in 0 .. json_scratch_max_keys + 1 {
		sb << '"k${i}": ${i}'
	}
	doc := '{' + sb.join(', ') + '}'
	n0 := json_scratch_pool_len()
	v := json_parse_strict_value(doc, sc_opts) or {
		assert false, err.msg()
		return
	}
	assert v.map_node().entries().len == json_scratch_max_keys + 1
	// acquire took one (when one was parked); release dropped it
	expect0 := if n0 > 0 { n0 - 1 } else { 0 }
	assert json_scratch_pool_len() == expect0
	// the pool is whole again after an ordinary parse
	_ := json_parse_strict_value('{"a": 1}', sc_opts) or {
		assert false, err.msg()
		return
	}
	assert json_scratch_pool_len() >= 1
}

// cx-core-data#72: a scratch whose stacks grew past json_scratch_max_bytes is
// dropped at release WITH its buffers freed, not left attached to the dead
// scratch (where a stale stack word held 12.6 MB through three collections on
// convert.json_300k) — and it is not parked
fn test_oversize_scratch_is_dropped_with_its_buffers_freed() {
	mut sc := &JsonScratch{}
	sc.vstack = []Node{cap: json_scratch_max_bytes / int(sizeof(Node)) + 1}
	sc.estack = []MapEntry{cap: 4}
	n0 := json_scratch_pool_len()
	json_scratch_release(sc)
	assert sc.vstack.cap == 0, 'the dropped scratch still holds a ${sc.vstack.cap}-slot value stack'
	assert sc.estack.cap == 0, 'the dropped scratch still holds a ${sc.estack.cap}-slot entry stack'
	assert json_scratch_pool_len() == n0
	// the entry stack past the bound alone drops the scratch the same way
	mut se := &JsonScratch{}
	se.estack = []MapEntry{cap: json_scratch_max_bytes / int(sizeof(MapEntry)) + 1}
	json_scratch_release(se)
	assert se.estack.cap == 0
	assert json_scratch_pool_len() == n0
}

fn sc_pool_has(sc &JsonScratch) bool {
	mut found := false
	for k in 0 .. json_scratch_stripes {
		mut mu := json_scratch_mus[k]
		mu.lock()
		for p in json_scratch_pool[k] {
			if voidptr(p) == voidptr(sc) {
				found = true
			}
		}
		mu.unlock()
	}
	return found
}

// the same through a parse: a 20,000-item array grows the value stack to
// 32,768 slots (786 KB); the parse that took the parked scratch drops it at
// release with the stack freed, and the items are the document's
fn test_wide_array_parse_frees_the_dropped_scratch() {
	sc := json_scratch_acquire()
	json_scratch_release(sc)
	assert sc_pool_has(sc), 'a small scratch was not parked'
	mut sb := []string{cap: 20000}
	for i in 0 .. 20000 {
		sb << '${i}'
	}
	v := json_parse_strict_value('[' + sb.join(',') + ']', sc_opts) or {
		assert false, err.msg()
		return
	}
	items := v.element().items
	assert items.len == 20000
	assert items[19999].scalar_value().int_value() == 19999
	assert !sc_pool_has(sc), 'the wide parse did not take the parked scratch'
	assert sc.vstack.cap == 0, 'the dropped scratch still holds a ${sc.vstack.cap}-slot value stack'
	assert sc.estack.cap == 0
}

// an object past json_dup_scan_max keys indexes its keys in a map built at
// that point (not one per object): a duplicate there is still refused, and
// lenient last-value-wins still lands on the first entry
fn test_wide_object_duplicate_keys_through_the_index() {
	mut sb := []string{}
	for i in 0 .. 24 {
		sb << '"k${i}": ${i}'
	}
	sb << '"k3": 99'
	doc := '{' + sb.join(', ') + '}'
	json_parse_strict_value(doc, sc_opts) or {
		assert err.msg().contains(json_err_dup_key), err.msg()
		assert err.msg().contains('k3'), err.msg()
		lenient := json_parse_strict_value(doc, JsonParseOpts{ lenient: true, max_depth: 64 }) or {
			assert false, err.msg()
			return
		}
		m := lenient.map_node()
		assert m.entries().len == 24
		assert m.entries()[3].key_value.string_value() == 'k3'
		assert m.entries()[3].value.scalar_value().int_value() == 99
		return
	}
	assert false, 'a duplicate key in a wide object parsed strictly'
}

fn sc_parse_many(n int) int {
	mut ok := 0
	for i in 0 .. n {
		_ := json_parse_strict_value('{"id": ${i}, "name": "n${i}", "tags": ["a", "b"]}', sc_opts) or {
			continue
		}
		ok++
	}
	return ok
}

// cx-private#1910: the pool is striped — parses on several threads park their
// scratch on several stripes (one mutex each, not one for the process), and
// the total stays within json_scratch_pool_cap
fn test_scratch_pool_is_striped_across_threads() {
	mut ths := []thread int{}
	for _ in 0 .. 8 {
		ths << spawn sc_parse_many(200)
	}
	mut parsed := 0
	for t in ths {
		parsed += t.wait()
	}
	assert parsed == 8 * 200
	assert json_scratch_pool_len() <= json_scratch_pool_cap
	mut used := 0
	for k in 0 .. json_scratch_stripes {
		mut mu := json_scratch_mus[k]
		mu.lock()
		if json_scratch_pool[k].len > 0 {
			used++
		}
		mu.unlock()
	}
	assert used >= 2, 'eight parsing threads parked their scratch on ${used} stripe(s)'
}

// cx-examples#296/#298: the number fast path (digits accumulated while
// scanned, Clinger's exact f64 path for floats) answers the correctly rounded
// f64 of every literal, and leaves the long, wide-exponent and over-i64
// numerals to the text path. The float reference is Python's float() (a
// correctly rounded reader), NOT V's strconv.atof64, which is 1 ulp off on
// some literals (86379243.715156e10: strconv 0x43a7f99d4a402ce3, correct
// 0x43a7f99d4a402ce2). json_number_oracle holds Python's bits for the named
// literals; json_number_oracle_digest is Python's FNV-1a 64 over the bits of
// the 6,000 seeded literals below, in order, from:
//   seed=0x9e3779b97f4a7c15; h=0xcbf29ce484222325
//   3000 x: seed=(seed*6364136223846793005+1442695040888963407)&(2**64-1)
//     ip=(seed>>33)%10**8; fr=(seed>>7)%10**6; ex=(seed>>50)%31-15
//     for lit in ('%d.%06de%d'%(ip,fr,ex), '%d.%06d'%(ip,fr)):
//       b=struct.unpack('<Q',struct.pack('<d',float(lit)))[0]
//       for k in range(8): h^=(b>>8*k)&0xff; h=h*0x100000001b3&(2**64-1)
const json_number_oracle = {
	'0.0':                      u64(0x0000000000000000)
	'-0.0':                     u64(0x8000000000000000)
	'0.5':                      u64(0x3fe0000000000000)
	'9.25':                     u64(0x4022800000000000)
	'18.5':                     u64(0x4032800000000000)
	'3.141592653589793':        u64(0x400921fb54442d18)
	'2.718281828459045':        u64(0x4005bf0a8b145769)
	'0.1':                      u64(0x3fb999999999999a)
	'0.2':                      u64(0x3fc999999999999a)
	'0.30000000000000004':      u64(0x3fd3333333333334)
	'1e22':                     u64(0x4480f0cf064dd592)
	'1e23':                     u64(0x44b52d02c7e14af6)
	'1e-22':                    u64(0x3b5e392010175ee6)
	'1e-23':                    u64(0x3b282db34012b251)
	'9007199254740993.0':       u64(0x4340000000000000)
	'9007199254740992.5':       u64(0x4340000000000000)
	'1234567890123456789.0':    u64(0x43b12210f47de981)
	'0.0000000000000000000001': u64(0x3b5e392010175ee6)
	'1.7976931348623157e308':   u64(0x7fefffffffffffff)
	'5e-324':                   u64(0x0000000000000001)
	'2.2250738585072014e-308':  u64(0x0010000000000000)
	'123456.789e3':             u64(0x419d6f3454000000)
	'1E+2':                     u64(0x4059000000000000)
	'1e-0005':                  u64(0x3ee4f8b588e368f1)
	'1e00001':                  u64(0x4024000000000000)
	'4.35':                     u64(0x4011666666666666)
	'0.000123':                 u64(0x3f201f31f46ed246)
	'-12.5e-3':                 u64(0xbf8999999999999a)
	'86379243.715156e10':       u64(0x43a7f99d4a402ce2)
}

const json_number_oracle_digest = u64(0x0f2486ac13aa67d2)

fn json_number_bits(lit string) u64 {
	n := json_parse_strict_value(lit, sc_opts) or {
		assert false, '${lit}: ${err.msg()}'
		return 0
	}
	return math.f64_bits(n.float_value())
}

fn test_number_fast_path_reads_the_correctly_rounded_float() {
	for lit, want in json_number_oracle {
		got := json_number_bits(lit)
		assert got == want, '${lit}: 0x${got:016x}, correctly rounded 0x${want:016x}'
	}
	// a literal longer than the reader's 128-byte stack copy (Python: 12300.0)
	long_lit := '0.' + '0'.repeat(200) + '123e205'
	assert json_number_bits(long_lit) == math.f64_bits(12300.0), long_lit
	mut seed := u64(0x9e3779b97f4a7c15)
	mut h := u64(0xcbf29ce484222325)
	mut off := []string{}
	for _ in 0 .. 3000 {
		seed = seed * 6364136223846793005 + 1442695040888963407
		int_part := (seed >> 33) % 100000000
		frac := (seed >> 7) % 1000000
		ex := int((seed >> 50) % 31) - 15
		for lit in ['${int_part}.${frac:06}e${ex}', '${int_part}.${frac:06}'] {
			b := json_number_bits(lit)
			for k in 0 .. 8 {
				h ^= (b >> (8 * k)) & 0xff
				h *= 0x100000001b3
			}
			if off.len < 5 && b != math.f64_bits(lit.f64()) {
				off << lit
			}
		}
	}
	assert h == json_number_oracle_digest, 'seeded literals digest 0x${h:016x}, Python 0x${json_number_oracle_digest:016x} (literals where the reader and strconv differ: ${off})'
}

// the int side of the fast path answers json_parse_i64 exactly, and the
// over-i64 numerals keep the text path's bigint reading
fn test_number_fast_path_ints_match_the_text_path() {
	mut lits := ['0', '-0', '1', '-1', '42', '999999999999999999', '-999999999999999999',
		'1000000000000000000', '9223372036854775807', '-9223372036854775808']
	mut seed := u64(0x9e3779b97f4a7c15)
	for _ in 0 .. 3000 {
		seed = seed * 6364136223846793005 + 1442695040888963407
		lits << '-${(seed >> 11) % 10000000000000000}'
		lits << '${seed % 1000000000000000000}'
	}
	for lit in lits {
		n := json_parse_strict_value(lit, sc_opts) or {
			assert false, '${lit}: ${err.msg()}'
			return
		}
		iv := json_parse_i64(lit) or {
			assert false, '${lit}: not an i64'
			return
		}
		assert n.int_value() == iv, '${lit}: ${n.int_value()} vs ${iv}'
	}
	for lit in ['9223372036854775808', '18446744073709551615'] {
		n := json_parse_strict_value(lit, sc_opts) or {
			assert false, '${lit}: ${err.msg()}'
			return
		}
		assert n.skind == .bigint_type, '${lit}: the over-i64 numeral reads as ${n.skind}'
	}
}

// cx-private#1869: the duplicate-key scan compares interned keys by pointer
// while every key so far is the intern table's; an escaped key (not interned)
// switches the scan back to text, so a duplicate is refused either way round.
fn test_1869_duplicate_keys_refuse_with_and_without_interning() {
	for src in ['{"a":1,"b":2,"a":3}', '{"a":1,"\\u0061":2}', '{"\\u0061":1,"a":2}',
		'{"k":{"a":1,"a":2}}'] {
		if _ := json_parse_strict_value(src, JsonParseOpts{}) {
			assert false, 'accepted a duplicate key: ${src}'
		}
	}
	v := json_parse_strict_value('{"x":{"a":1},"a":{"a":2},"b":[{"a":3,"b":4}]}', JsonParseOpts{}) or {
		panic(err)
	}
	assert v.map_node().len() == 3
}

// cx-private#1869: parse_string_k jumps straight to the first quote,
// backslash or control byte of an eight-byte word. Every length and every
// position of that byte reads the same string a byte loop reads.
fn test_1869_string_scan_finds_the_first_special_byte_at_every_offset() {
	for n in 0 .. 24 {
		body := 'abcdefghijklmnopqrstuvwxyz'[..n]
		v := json_parse_strict_value('["${body}","${body}\\n${body}","é${body}"]', JsonParseOpts{}) or {
			panic('${n}: ${err}')
		}
		items := v.element().items
		assert items[0].scalar_value().string_value() == body
		assert items[1].scalar_value().string_value() == body + '\n' + body
		assert items[2].scalar_value().string_value() == 'é' + body
		bad := '["${body}' + '\x01' + 'x"]'
		if _ := json_parse_strict_value(bad, JsonParseOpts{}) {
			assert false, 'accepted a raw control byte at ${n}'
		}
	}
	if _ := json_parse_strict_value('{"abcdefghij":1,"abcdefghi\\u006a":2}', JsonParseOpts{}) {
		assert false, 'an escaped duplicate of a long key was accepted'
	}
}

// cx-private#1869: a key read at the slot of the same key in the record before
// (json_key_slot) is that record's canonical string; a key of the same length
// and other bytes at that slot, a key past the sixteenth, and a nested object's
// keys read their own text, and a duplicate is refused whichever way it was
// read
fn test_1869_recent_key_slots_answer_the_key_at_their_position() {
	mut fields := []string{}
	for i in 0 .. 20 {
		fields << '"f${i:02}":${i}'
	}
	rec := '{' + fields.join(',') + ',"in":{"f00":"x","g":1}}'
	other := '{"f00":1,"f01":2,"zz":3}'
	src := '[' + rec + ',' + rec + ',' + other + ',' + rec + ']'
	v := json_parse_strict_value(src, sc_opts) or {
		assert false, err.msg()
		return
	}
	items := v.element().items
	assert items.len == 4
	for r in [0, 1, 3] {
		es := items[r].map_node().entries()
		assert es.len == 21
		for i in 0 .. 20 {
			assert es[i].key_value.string_value() == 'f${i:02}'
			// the same canonical string in every record
			assert voidptr(es[i].key_value.string_value().str) == voidptr(items[0].map_node().entries()[i].key_value.string_value().str)
		}
		inner := es[20].value.map_node().entries()
		assert inner[0].key_value.string_value() == 'f00'
		assert inner[1].key_value.string_value() == 'g'
	}
	o := items[2].map_node().entries()
	assert o.len == 3
	assert o[2].key_value.string_value() == 'zz'
	// a duplicate read through a slot hit is refused
	for dup in ['[{"a":1,"b":2},{"a":1,"a":2}]', '[{"a":1,"b":2},{"a":1,"b":2,"a":3}]'] {
		if _ := json_parse_strict_value(dup, sc_opts) {
			assert false, 'accepted a duplicate key: ${dup}'
		}
	}
}

// cx-private#1923: a thread keeps one stripe, handed round-robin, so eight
// parsing threads hold eight stripes (the stack-address hash put several of
// 28 [par] workers on one lock) and the pool stays within its cap.
// cx-core-data#79: the eight are LIVE together while their stripes are read —
// a start barrier (every worker started before any parses) and a hold (no
// worker returns before all eight stripes are in), so a thread that finished
// early can never be reused for a later worker and report its stripe twice.
fn scratch_stripe_worker(ready chan bool, start chan bool, ch chan int, hold chan bool) {
	ready <- true
	_ := <-start
	mut k := -1
	mut ok := true
	for i in 0 .. 200 {
		_ := json_parse_strict_value('{"k": ${i}, "v": ["a", "b"]}', sc_opts) or {
			ok = false
			break
		}
	}
	if ok {
		k = json_scratch_stripe()
	}
	ch <- k
	_ := <-hold
}

fn test_scratch_one_stripe_per_thread() {
	ready := chan bool{cap: 8}
	start := chan bool{cap: 8}
	ch := chan int{cap: 8}
	hold := chan bool{cap: 8}
	mut ths := []thread{}
	for _ in 0 .. 8 {
		ths << spawn scratch_stripe_worker(ready, start, ch, hold)
	}
	for _ in 0 .. 8 {
		_ := <-ready
	}
	for _ in 0 .. 8 {
		start <- true
	}
	mut ks := []int{}
	for _ in 0 .. 8 {
		ks << <-ch
	}
	for _ in 0 .. 8 {
		hold <- true
	}
	ths.wait()
	mut seen := map[int]bool{}
	for k in ks {
		assert k >= 0, 'a parse on a worker thread was refused'
		assert k < json_scratch_stripes
		seen[k] = true
	}
	assert seen.len == 8, 'eight live parsing threads share a stripe: ${seen}'
	assert json_scratch_pool_len() <= json_scratch_pool_cap
}

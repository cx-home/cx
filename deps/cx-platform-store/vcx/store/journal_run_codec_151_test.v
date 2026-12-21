module store

// cx-platform-store#151 (design-store151a, change 2, piece P3 red/green (1)):
// the run lane's frame codec. An entry rebuilt from a frame is the classic
// append's entry BYTE FOR BYTE and carries the same chain hash; the payload's
// address is recomputed from the frame's bytes as the put computes it.
//   (a) golden vectors over three algos, the default and a named stream, every
//       ts spelling and prev-hash kind: encode -> decode answers every value as
//       written; each rebuilt entry renders as jrn_build_entry's over the
//       classic values; each frame hash is jrn_chain_hash of its values;
//   (b) the format is pinned: the vector's bytes hash to a literal, and the
//       first entries' chain hashes are literals (a change to the bytes or to
//       the chain is a red here, not a silent re-hash);
//   (c) a live journal on mem://: the entry documents today's append stores
//       read back byte-equal to the frames' rebuilt entries;
//   (d) the byte budget: a frame is its payload + at most 48 B (32 B digest);
//   (e) a torn record (every prefix) and a record with trailing bytes refuse;
//       a run the frame form cannot answer byte-equal is refused at encode.
import code { caps_set_all, is_err_value, render_canonical }
import crypto.sha256
import cx
import encoding.hex

struct JrcVec {
	tenant    string
	stream    string
	algo      string
	first_seq int
	prev      string
	events    []string
	actors    []string
	auths     []string
	ts        []string
}

fn jrc_events() []string {
	return [
		'[delta op=:create identity="r-1" [record [id "r-1"] [name "Ada"]]]',
		'[delta op=:update identity="r-2" [record [id "r-2"] [n 42] [ok true]]]',
		'[delta op=:delete identity="r-3"]',
		'[audit-record kind=login actor="svc:a" [detail "a reason with spaces"]]',
		'[event [map [k "v"] [n 1.5]]]',
	]
}

// jrc_canon — the payload document's strict-canonical text and the address a
// put gives it: the node lane when it answers, the text lane otherwise
// (store_put_prep_doc's choice).
fn jrc_canon(src string) (string, string) {
	ev := (cx.parse(src) or { panic('parse ${src}') }).elements[0]
	if h, canon := store_node_hash_text(ev) {
		return canon, h
	}
	text := render_canonical(ev)
	canon := cx.cx_text_canonical(text) or { panic('canonical ${src}') }
	return canon, cx.cx_text_hash(text) or { panic('hash ${src}') }
}

// jrc_build — the run of a vector and, beside it, the classic entries' texts
// built from the same values the classic append builds them from.
fn jrc_build(v JrcVec) (JrnRun, []string) {
	mut frames := []JrnRunFrame{}
	mut classic := []string{}
	mut prev := v.prev
	for i, src in v.events {
		canon, addr := jrc_canon(src)
		assert jrn_run_payload_addr(canon) == addr, 'payload ${i}: the frame address ${jrn_run_payload_addr(canon)} is not the put address ${addr}'
		seq := v.first_seq + i
		actor := v.actors[i % v.actors.len]
		auth := v.auths[i % v.auths.len]
		ts := v.ts[i % v.ts.len]
		h := jrn_chain_hash(v.algo, seq, v.tenant, v.stream, actor, auth, ts, prev, addr) or {
			panic('chain hash')
		}
		classic << render_canonical(jrn_build_entry(seq, v.tenant, v.stream, actor, auth,
			ts, prev, h, addr))
		frames << JrnRunFrame{
			actor:     actor
			authority: auth
			ts:        ts
			payload:   canon
			hash:      h
		}
		prev = h
	}
	return JrnRun{
		tenant:    v.tenant
		stream:    v.stream
		algo:      v.algo
		first_seq: v.first_seq
		prev_hash: v.prev
		frames:    frames
	}, classic
}

fn jrc_vectors() []JrcVec {
	return [
		JrcVec{
			tenant:    'tenant-1'
			stream:    ''
			algo:      'sha2-256'
			first_seq: 1
			prev:      jrn_genesis_prev
			events:    jrc_events()
			actors:    ['service:sync', 'user:ada']
			auths:     ['binding:t']
			// jrn_ts_for's form, a ms instant, and spellings kept as strings
			ts: ['1970-01-01T00:00:01Z', '2026-12-08T13:04:53.120Z', '2026-12-08T13:04:53+01:00',
				'2026-12-08T13:04:53.1Z', '1970-01-01T00:00:05Z']
		},
		JrcVec{
			tenant:    'acme'
			stream:    't/x'
			algo:      'blake3'
			first_seq: 101
			prev:      'blake3:' + 'ab'.repeat(32)
			events:    jrc_events()
			actors:    ['service:t']
			auths:     ['binding:t', 'binding:u']
			ts:        ['2026-12-08T00:00:00Z', '1969-12-31T23:59:59.999Z']
		},
		JrcVec{
			tenant:    'acme'
			stream:    'audit/x'
			algo:      'sha2-512'
			first_seq: 7
			prev:      'snapshot-anchor:sha2-256:' + 'cd'.repeat(32)
			events:    jrc_events()[..3]
			actors:    ['a']
			auths:     ['b']
			ts:        ['2026-02-30T00:00:00Z', '2026-12-08T13:04:53Z']
		},
		JrcVec{
			tenant:    't'
			stream:    ''
			algo:      'sha2-384'
			first_seq: 2
			prev:      'sha2-384:' + 'ee'.repeat(48)
			events:    jrc_events()[3..]
			actors:    ['a']
			auths:     ['a']
			ts:        ['9999-12-31T23:59:59Z']
		},
	]
}

fn jrc_same(a JrnRun, b JrnRun, what string) {
	assert a.tenant == b.tenant, '${what}: tenant'
	assert a.stream == b.stream, '${what}: stream'
	assert a.algo == b.algo, '${what}: algo'
	assert a.first_seq == b.first_seq, '${what}: first seq'
	assert a.prev_hash == b.prev_hash, '${what}: prev-hash ${a.prev_hash} vs ${b.prev_hash}'
	assert a.frames.len == b.frames.len, '${what}: count'
	for i in 0 .. a.frames.len {
		x := a.frames[i]
		y := b.frames[i]
		assert x.actor == y.actor, '${what} frame ${i}: actor'
		assert x.authority == y.authority, '${what} frame ${i}: authority'
		assert x.ts == y.ts, '${what} frame ${i}: ts `${x.ts}` vs `${y.ts}`'
		assert x.payload == y.payload, '${what} frame ${i}: payload'
		assert x.hash == y.hash, '${what} frame ${i}: hash'
	}
}

// (a) + (d)
fn test_run_codec_golden_vectors() {
	for vi, v in jrc_vectors() {
		run, classic := jrc_build(v)
		b := jrn_run_encode(&run) or { panic('vector ${vi}: encode ${err}') }
		dec := jrn_run_decode(b) or { panic('vector ${vi}: decode ${err}') }
		jrc_same(run, dec, 'vector ${vi}')
		mut paysum := 0
		for i in 0 .. dec.frames.len {
			got := render_canonical(jrn_run_entry(&dec, i))
			assert got == classic[i], 'vector ${vi} entry ${i}:\n  run     ${got}\n  classic ${classic[i]}'
			f := dec.frames[i]
			h := jrn_chain_hash(dec.algo, dec.seq_at(i), dec.tenant, dec.stream, f.actor,
				f.authority, f.ts, dec.prev_at(i), jrn_run_payload_addr(f.payload)) or {
				panic('rehash')
			}
			assert h == f.hash, 'vector ${vi} entry ${i}: the frame hash is not the chain hash of its values'
			paysum += f.payload.len
		}
		assert dec.head_hash() == run.frames.last().hash
		// (d) the byte budget: header + payloads + <= 48 B a frame over a
		// 32-byte digest (dlen - 32 more for a longer one)
		head := jrn_run_encode(&JrnRun{ ...run, frames: [] }) or { panic('empty encode') }
		dlen := jrn_run_digest_len(v.algo)
		over := b.len - head.len - paysum
		// a name's bytes ride the frame that first uses it
		mut tab := 0
		mut seen := map[string]bool{}
		for f in run.frames {
			for s in [f.actor, f.authority] {
				if s !in seen {
					seen[s] = true
					tab += s.len + 1
				}
			}
		}
		per := f64(over - tab) / f64(run.frames.len)
		println('RUN-CODEC vector ${vi} ${v.algo}: ${run.frames.len} frames, ${b.len} B, payloads ${paysum} B, ${per:.1f} B a frame over its payload')
		// a frame with a string ts carries the ts's bytes too
		mut ts_str := 0
		for f in run.frames {
			if _, _ := jrn_run_ts_number(f.ts) {
			} else {
				ts_str += f.ts.len
			}
		}
		assert over - tab - ts_str <= run.frames.len * (48 + dlen - 32), 'vector ${vi}: ${over - tab - ts_str} B over ${run.frames.len} frames is over the 48 B budget'
	}
}

// the number ts forms: a ts the frame stores as a number renders back as itself
fn test_run_codec_ts_forms() {
	for ts in ['1970-01-01T00:00:00Z', '1970-01-01T00:00:01Z', '2026-12-08T13:04:53Z',
		'2026-12-08T13:04:53.000Z', '2026-12-08T13:04:53.999Z', '1969-12-31T23:59:59.999Z',
		'2000-02-29T12:00:00Z', '9999-12-31T23:59:59Z'] {
		kind, v := jrn_run_ts_number(ts) or { panic('${ts} has a number form') }
		assert jrn_run_ts_render(kind, v) == ts, ts
	}
	for ts in ['2026-02-30T00:00:00Z', '2026-12-08T13:04:53+01:00', '2026-12-08T13:04:53.1Z',
		'2026-12-08 13:04:53Z', '2026-12-08T24:00:00Z', '', 'epoch:00:00:01'] {
		if _, _ := jrn_run_ts_number(ts) {
			assert false, '${ts} must keep its string form'
		}
	}
	// the classic append's synthetic ts takes the seconds form
	for seq in [1, 59, 86400, 1_000_000] {
		ts := jrn_ts_for(cx.mk_element(cx.Element{ name: 'map' }), seq)
		kind, v := jrn_run_ts_number(ts) or { panic('${ts}') }
		assert kind == jrn_run_ts_secs && v == i64(seq), ts
	}
}

// (b) the format and the chain are pinned
fn test_run_codec_pinned() {
	run, _ := jrc_build(jrc_vectors()[0])
	b := jrn_run_encode(&run) or { panic(err) }
	digest := sha256.sum256(b).hex()
	println('RUN-CODEC pinned: ${b.len} B sha256 ${digest}; entry 1 ${run.frames[0].hash}; entry 5 ${run.frames[4].hash}')
	assert b.len == jrc_pin_len, 'vector 0 encodes to ${b.len} B, pinned ${jrc_pin_len}'
	assert digest == jrc_pin_bytes, 'vector 0 bytes changed: ${digest}'
	assert run.frames[0].hash == jrc_pin_h1, 'entry 1 chain hash changed: ${run.frames[0].hash}'
	assert run.frames[4].hash == jrc_pin_h5, 'entry 5 chain hash changed: ${run.frames[4].hash}'
}

// read 12-08 on store df77624f (core 41d5f2ca, data e630f280): the bytes of
// format version 1, and the chain hashes today's jrn_chain_hash gives
const jrc_pin_len = 596
const jrc_pin_bytes = '6bd7fbebb6c96545ab07bd2e893671f03f4bddd9ece52dda7dfc5382cc381d40'
const jrc_pin_h1 = 'sha2-256:bb5dcd08d766ac5473bdbcfa7c08f3d79a5b65bb6d3e189b757261d04882dd68'
const jrc_pin_h5 = 'sha2-256:b43b7ab03d1027fe582dc11b71807f4ac5ac6ed8df7a24e68bdcb62a0ecb298a'

// (c) today's append on mem://: its stored entries are the frames' entries
fn jrc_live(stream string) {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('mem://jrc-${stream.len}'),
		cx.mk_string('tenant-1')]) or { panic('open') }
	assert !is_err_value(j), render_canonical(j)
	mut jj, _, ok := jrn_get_open(j)
	assert ok
	clocks := ['2026-12-08T13:04:53.120Z', '', '2026-12-08T13:04:53+01:00']
	mut frames := []JrnRunFrame{}
	mut texts := []string{}
	for i, src in jrc_events() {
		ev := (cx.parse(src) or { panic('parse') }).elements[0]
		mut at := [cx.mk_entry('actor', cx.mk_string('service:${i % 2}')),
			cx.mk_entry('authority', cx.mk_string('binding:t'))]
		if stream != '' {
			at << cx.mk_entry('stream', cx.mk_string(stream))
		}
		clock := clocks[i % clocks.len]
		mut opts := []cx.MapEntry{}
		if clock != '' {
			opts << cx.mk_entry('clock', cx.mk_string(clock))
		}
		r := journal_stdlib_builtin('journal-append', [j, ev, cx.mk_map(at), cx.mk_map(opts)]) or {
			panic('append')
		}
		assert !is_err_value(r), render_canonical(r)
		seq := i + 1
		text := jrn_store_entry_text(jj.store_id, jj.tenant, stream, seq) or {
			panic('entry ${seq} text')
		}
		e := jrn_parse_entry(text) or { panic('entry ${seq} parse') }
		addr := jrn_entry_attr(e, 'payload')
		ptext := jrn_store_get_doc_text(jj.store_id, addr) or { panic('payload ${seq}') }
		canon := cx.cx_text_canonical(ptext) or { panic('canon') }
		assert jrn_run_payload_addr(canon) == addr, 'seq ${seq}: payload address from its stored bytes'
		frames << JrnRunFrame{
			actor:     jrn_entry_attr(e, 'actor')
			authority: jrn_entry_attr(e, 'authority')
			ts:        jrn_entry_attr(e, 'ts')
			payload:   canon
			hash:      jrn_entry_attr(e, 'hash')
		}
		texts << text
	}
	run := JrnRun{
		tenant:    jj.tenant
		stream:    stream
		algo:      jj.hash_algo
		first_seq: 1
		prev_hash: jrn_genesis_prev
		frames:    frames
	}
	dec := jrn_run_decode(jrn_run_encode(&run) or { panic(err) }) or { panic(err) }
	for i, text in texts {
		got := render_canonical(jrn_run_entry(&dec, i))
		want := render_canonical(cx.mk_element(jrn_parse_entry(text) or { panic('p') }))
		assert got == want, 'live ${stream} entry ${i + 1}:\n  run   ${got}\n  today ${want}'
	}
}

fn test_run_codec_live_mem_default() {
	jrc_live('')
}

fn test_run_codec_live_mem_named() {
	jrc_live('sync/x')
}

// (e) torn and foreign records refuse; a run the form cannot answer refuses
fn test_run_codec_refusals() {
	run, _ := jrc_build(jrc_vectors()[1])
	b := jrn_run_encode(&run) or { panic(err) }
	// a cut inside the header or a frame refuses; a cut on a frame's end reads
	// as the frames before it (the record carries no count: in the log the
	// record's CRC makes a run all or nothing — the crash test reads that)
	mut ends := map[int]int{}
	mut grow := jrn_run_enc_start(run.tenant, run.stream, run.algo, run.first_seq,
		run.prev_hash, 0) or { panic(err) }
	ends[grow.buf.len] = 0
	for f in run.frames {
		grow.add(f.actor, f.authority, f.ts, f.payload, f.hash) or { panic(err) }
		ends[grow.buf.len] = grow.count
	}
	assert grow.buf == b, 'a run grown frame by frame is the run encoded whole'
	for cut in 0 .. b.len {
		if d := jrn_run_decode(b[..cut]) {
			n := ends[cut] or {
				assert false, 'a record cut at byte ${cut} of ${b.len} (inside a frame) decoded'
				continue
			}
			assert d.frames.len == n, 'cut ${cut}: ${d.frames.len} frames, the boundary holds ${n}'
			jrc_same(JrnRun{ ...run, frames: run.frames[..n] }, d, 'cut ${cut}')
		} else {
			assert cut !in ends || cut < ends.keys()[0], 'a record cut on a frame end (${cut}) refused'
		}
	}
	mut long := b.clone()
	long << u8(0)
	if _ := jrn_run_decode(long) {
		assert false, 'a record with a stray byte past its last frame decoded'
	}
	mut v2 := b.clone()
	v2[0] = 2
	if _ := jrn_run_decode(v2) {
		assert false, 'a version-2 record decoded'
	}
	f0 := run.frames[0]
	bad := [
		JrnRun{
			...run
			algo: 'md5'
		},
		JrnRun{
			...run
			first_seq: 0
		},
		JrnRun{
			...run
			frames: [JrnRunFrame{
				...f0
				hash: f0.hash.to_upper()
			}]
		},
		JrnRun{
			...run
			frames: [JrnRunFrame{
				...f0
				hash: 'sha2-256:' + f0.hash.all_after(':')
			}]
		},
		JrnRun{
			...run
			frames: [JrnRunFrame{
				...f0
				payload: 'x'.repeat(jrn_run_payload_max + 1)
			}]
		},
	]
	for i, r in bad {
		if _ := jrn_run_encode(&r) {
			assert false, 'bad run ${i} encoded'
		}
	}
	// an empty run is a header only, and answers its prev as its head
	e := jrn_run_decode(jrn_run_encode(&JrnRun{ ...run, frames: [] }) or { panic(err) }) or {
		panic(err)
	}
	assert e.frames.len == 0 && e.head_hash() == run.prev_hash
}

// (7) the encoder's fast paths answer what the render-back and hex.decode
// answered (store#151: the file:// lane's encode): a ts is taken as a number
// exactly when it renders back as itself, over every day of years around the
// leap rules and the 1970 edge plus impossible days, in both forms; a digest
// is decoded byte-equal to hex.decode, and a refused one leaves the encoder's
// bytes and names as they were
fn test_codec_fast_paths_agree_151() {
	mut n := 0
	for y in [1969, 1970, 1971, 1999, 2000, 2001, 2024, 2026, 2099, 2100, 2400] {
		for mo in 1 .. 13 {
			for d in 1 .. 32 {
				for form in 0 .. 2 {
					ts := if form == 0 {
						'${y:04}-${mo:02}-${d:02}T${(d * 7) % 24:02}:${(d * 13) % 60:02}:${(mo * 11) % 60:02}Z'
					} else {
						'${y:04}-${mo:02}-${d:02}T23:59:59.${(d * 37) % 1000:03}Z'
					}
					secs := jrn_run_civil_days(y, mo, d) * 86400
					if kind, v := jrn_run_ts_number(ts) {
						assert jrn_run_ts_render(kind, v) == ts, ts
						n++
					} else {
						// refused: the render of the same parse is not the string
						h := ts[11..13].int()
						mi := ts[14..16].int()
						s := ts[17..19].int()
						mut v := secs + i64(h) * 3600 + i64(mi) * 60 + i64(s)
						kind := if form == 0 { jrn_run_ts_secs } else { jrn_run_ts_ms }
						if form == 1 {
							v = v * 1000 + i64(ts[20..23].int())
						}
						assert jrn_run_ts_render(kind, v) != ts, 'refused but renders back: ${ts}'
					}
				}
			}
		}
	}
	assert n > 7000
	for k in 0 .. 64 {
		mut hx := ''
		for b in 0 .. 32 {
			hx += '${(k * 31 + b * 7) % 256:02x}'
		}
		mut buf := []u8{}
		assert jrn_run_digest_ok('sha2-256:${hx}', 'sha2-256', 32)
		jrn_run_put_digest(mut buf, 'sha2-256:${hx}', 9, 32)
		assert buf == hex.decode(hx) or { panic(err) }
	}
	mut e := jrn_run_enc_start('t', 's', 'sha2-256', 1, jrn_genesis_prev, 64) or { panic(err) }
	before := e.buf.clone()
	for bad in ['sha2-256:${'A'.repeat(64)}', 'sha2-256:${'0'.repeat(63)}', 'sha2-256:${'0'.repeat(62)}zz',
		'sha2-512:${'0'.repeat(64)}'] {
		e.add('actor:new', 'auth:new', '2026-12-08T13:04:05Z', 'p', bad) or {
			assert e.buf == before, bad
			assert e.names.len == 0, bad
			continue
		}
		assert false, 'took ${bad}'
	}
}

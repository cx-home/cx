module store

// https://github.com/cx-home/cx-platform-store/issues/189 (the guard's file:// laned read): a
// sealed run read allocated 828 B a frame, 422 B of it in jrun_blob_decode, for a body of
// 127 B a frame. compress.zlib's inflate grew its output from empty by doubling (about twice
// the body in all), and the compressed blob was copied once before it. The decode now
// allocates the body and little more: at most 1.25 times the body and 1 KB, read at three
// body sizes (RULING QUAL-1) and on a body that compresses far better than a run's.
import compress.zlib
import crypto.sha256

const jbd189_max_ratio = 1.25

const jbd189_slack = u64(1024)

// jbd189_body — a body shaped like a run's: an event's text and a 32-byte digest a frame,
// the digest incompressible, as a frame's hash is
fn jbd189_body(min int, repetitive bool) []u8 {
	mut b := []u8{cap: min + 256}
	mut i := 0
	for b.len < min {
		if repetitive {
			b << 'service:a binding:t [delta op=:create]'.bytes()
		} else {
			b << '[delta op=:create identity="r-${i}" [record [id "r-${i}"] [qty ${i * 7}]] [amount ${i}]]'.bytes()
			b << sha256.sum256('frame ${i}'.bytes())
		}
		i++
	}
	return b
}

fn jbd189_decode_bytes(body []u8) (u64, int) {
	raw := jrun_blob_encode(body)
	// warm: the first decode's one-time costs out of the reading
	_ := jrun_blob_decode(raw) or { panic(err) }
	gc_collect()
	a0 := gc_total_allocated()
	out := jrun_blob_decode(raw) or { panic(err) }
	a1 := gc_total_allocated()
	assert out == body, 'the decoded body differs from the encoded one (${out.len} B against ${body.len} B)'
	return a1 - a0, raw.len
}

fn test_a_run_blob_decodes_within_a_quarter_over_its_body_189() {
	assert gc_total_allocated() > 0, 'no collector meters allocation'
	mut rows := []string{}
	mut fails := []string{}
	for size in [16 * 1024, 128 * 1024, 512 * 1024] {
		for rep in [false, true] {
			body := jbd189_body(size, rep)
			got, rawn := jbd189_decode_bytes(body)
			bound := u64(f64(body.len) * jbd189_max_ratio) + jbd189_slack
			kind := if rep { 'repetitive' } else { 'run-shaped' }
			rows << '${kind} ${body.len} B (blob ${rawn} B): ${got} B'
			if got > bound {
				fails << '${kind} ${body.len} B: ${got} B allocated, bound ${bound} B'
			}
		}
	}
	println('JBD-189 jrun_blob_decode bytes: ${rows.join('; ')}')
	assert fails.len == 0, 'jrun_blob_decode allocates at most 1.25 x the body + 1 KB: ${fails.join('; ')}'
}

// a blob that is not a run object, and a corrupt one, still refuse
fn test_a_bad_blob_still_refuses_189() {
	if _ := jrun_blob_decode('not a run') {
		assert false, 'a non-run blob decoded'
	}
	raw := jrun_blob_encode(jbd189_body(4096, false))
	mut bad := raw.bytes()
	bad[bad.len - 3] ^= 0x5a
	if _ := jrun_blob_decode(bad.bytestr()) {
		assert false, 'a corrupt blob decoded'
	}
}

// jbd189_random — `n` bytes no compressor shrinks (a run's digests are such bytes)
fn jbd189_random(n int) []u8 {
	mut b := []u8{cap: n + 32}
	mut i := 0
	for b.len < n {
		b << sha256.sum256('random ${i}'.bytes())
		i++
	}
	return b[..n].clone()
}

// the inflate reads exactly what compress.zlib reads: random, run-shaped and repetitive
// bodies at the three sizes (and the body of every run a real seal wrote:
// journal_run_blob_read_189_test.v)
fn test_a_run_blob_inflates_as_compress_zlib_does_189() {
	for size in [16 * 1024, 128 * 1024, 512 * 1024] {
		for body in [jbd189_random(size), jbd189_body(size, false), jbd189_body(size, true)] {
			raw := jrun_blob_encode(body)
			h := jrun_blob_magic.len
			if raw[h] != jrun_form_zlib {
				// stored raw (incompressible): no stream to compare
				assert (jrun_blob_decode(raw) or { panic(err) }) == body
				continue
			}
			want := zlib.decompress(raw[h + 1..].bytes()) or { panic(err) }
			got := jrun_blob_decode(raw) or { panic(err) }
			assert got == want, '${size}: the inflate differs from compress.zlib'
			assert got == body
		}
	}
}

// a corrupt, truncated or over-long stream, or one whose checksum lies, refuses as
// compress.zlib refuses it: never a partial body
fn test_a_bad_stream_refuses_as_compress_zlib_does_189() {
	body := jbd189_body(128 * 1024, false)
	raw := jrun_blob_encode(body)
	h := jrun_blob_magic.len
	assert raw[h] == jrun_form_zlib
	mut cases := map[string]string{}
	// truncated: cut inside the stream at a few points, and the checksum cut off
	for cut in [h + 3, h + 100, raw.len / 2, raw.len - 4, raw.len - 1] {
		cases['truncated at ${cut} of ${raw.len}'] = raw[..cut]
	}
	// the checksum lies (the body's own size or bytes then lie with it)
	mut adler := raw.bytes()
	adler[adler.len - 1] ^= 0x01
	cases['checksum off by one bit'] = adler.bytestr()
	// a byte inside the stream flipped
	mut mid := raw.bytes()
	mid[raw.len / 2] ^= 0x5a
	cases['a byte flipped mid-stream'] = mid.bytestr()
	// bytes after the stream's end
	cases['trailing bytes'] = raw + 'tail'
	// no stream at all
	cases['an empty stream'] = raw[..h + 1]
	for name, bad in cases {
		zl := zlib.decompress(bad[h + 1..].bytes()) or { []u8{} }
		assert zl.len == 0 || zl != body, '${name}: compress.zlib reads it (the case is no case)'
		if got := jrun_blob_decode(bad) {
			assert false, '${name}: decoded to ${got.len} B; compress.zlib refuses it'
		}
	}
}

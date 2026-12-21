module code

// codec_sources_one_store_test.v — cx-private#2052: the five synthesized codec
// module sources (cx-stdlib/cx, xml, yaml, toml, md) are written into one
// store made at their size, once.
// Each was built by `src += …` of interpolated pieces: every piece and every
// partial source was its own allocation, and the collector does not run before
// a small program's first output. A built fasta's start allocated 37 KB
// (codec_module_source 21,646 B, codec_module_docs 15,650 B; allocation
// histogram, box-2 arm64) for the five sources it registers and never reads —
// more than a 16 KB page above what they hold, of a program whose whole peak
// is graded against Go's (fasta 25M peak 1.08 of Go, bar 1.05).
// The sources are process-wide, so this file holds this one test: it runs in
// a fresh process.

fn test_the_codec_sources_lie_end_to_end_in_one_store() {
	t := new_seeded_module_table()
	names := bundled_codec_module_names()
	mut prev_end := unsafe { &u8(nil) }
	mut prev := ''
	mut total := 0
	for fmt in names {
		key := 'cx-stdlib/${fmt}'
		s := t.registered_sources[key] or { panic('the table lacks ${key}') }
		// the text is the synthesis, byte for byte
		assert s == codec_module_source(fmt), '${key}: the registered source differs from its synthesis'
		assert s.contains('[?def parse ') && s.contains('[module-doc name=${fmt}'), '${key}: its defs and its docs'
		assert !s.contains('\x01'), '${key}: no template mark is left in the text'
		assert unsafe { s.str[s.len] } == 0, '${key}: the text ends at a NUL'
		if prev != '' {
			// one byte (the NUL) lies between a source and the next
			assert voidptr(unsafe { prev_end + 1 }) == voidptr(s.str), '${key} is not written after ${prev} in one store: each source is its own allocation'
		}
		prev_end = unsafe { s.str + s.len }
		prev = key
		total += s.len + 1
	}
	assert names.len == 5 && total > 8000, 'five sources, ${total} bytes'
}

module main

import encoding.binary

// payload_modules_index_test.v — cx-home/cx-core-code#268 (OUT's idle memory at
// parity with the Go twin). A built executable's modules section held each
// module as its key, its text's length and the text, one after the other, and
// read_modules walked it entry by entry to find the keys: the start read the
// header in front of every carried module's text — the first page of each one
// — though the run reads the bodies of a few defs (n-body: the headers of env,
// io, map, math and strings, five 16 KB pages of __LINKEDIT no def of the run
// reads; le/le_trace3 on native-268/purity-r47 f36a468cc, box-2 arm64). The
// section now opens with an index of every module's key, text offset and
// length, and read_modules decodes the section from the index alone.

fn modules_index_sample() map[string]string {
	return {
		'bundled:cx-stdlib/env':     'e'.repeat(15_000)
		'bundled:cx-stdlib/strings': 's'.repeat(30_000)
		'./m.cx':                    'm'.repeat(4_000)
		'\x00module-image:./m.cx':   'i'.repeat(600)
	}
}

// the header in front of each module's text: its 4-byte key length, the key and
// its 8-byte text length
fn entry_header_at(b []u8, key string, text string) int {
	mut kl := []u8{len: 4}
	binary.little_endian_put_u32(mut kl, u32(key.len))
	mut sl := []u8{len: 8}
	binary.little_endian_put_u64(mut sl, u64(text.len))
	mut h := kl.clone()
	h << key.bytes()
	h << sl
	for i := 0; i + h.len + text.len <= b.len; i++ {
		if b[i..i + h.len] == h && b[i + h.len..i + h.len + text.len].bytestr() == text {
			return i
		}
	}
	return -1
}

fn test_read_modules_takes_the_keys_from_the_index_not_the_entries() {
	mods := modules_index_sample()
	mut b := build_modules_bytes(mods)
	// every header in front of a module's text made unreadable: a reader that
	// walks the entries refuses the section; one that reads the index does not
	mut hit := 0
	for k, t in mods {
		at := entry_header_at(b, k, t)
		assert at >= 0, 'no entry for ${k}'
		for j in at .. at + 12 + k.len {
			b[j] = 0xff
		}
		hit++
	}
	assert hit == mods.len
	m := read_modules(b) or {
		assert false, 'read_modules walked the entries: a section with unreadable entry headers did not decode'
		return
	}
	assert m.len == mods.len, 'read_modules answered ${m.keys()}'
	for k, t in mods {
		assert m[k] == t, 'module ${k} decoded to ${m[k].len} bytes, not its ${t.len}'
	}
}

fn test_the_index_lies_in_front_of_every_module_text() {
	mods := modules_index_sample()
	b := build_modules_bytes(mods)
	mut first := b.len
	for k, t in mods {
		at := entry_header_at(b, k, t)
		if at < first {
			first = at
		}
	}
	// what read_modules reads to find the modules: the section up to the
	// first module's entry, a few hundred bytes for a program's closure
	assert first < 1024, 'the first module text begins at ${first}'
	m := read_modules(b[..b.len]) or { panic('the section does not decode') }
	assert m.len == mods.len
	for cut in [b[..b.len - 1], b[..first], b[..3]] {
		if mm := read_modules(cut) {
			assert false, 'a cut section decoded to ${mm.keys()}'
		}
	}
}

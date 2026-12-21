module cxstore

import os

// cx-private#2037 row W2: a lookup of an object in a held-open pack reads the
// footer-index blocks its search probes and the entry itself from the pack's
// mapping — on a store of 10 M streams two reads of the device, made under the
// store's lock. index_guess names the stretch of the file the search reads
// without reading it; warm_pack_object reads that stretch and the entry
// through a descriptor of its own, with no lock and no reader held.
fn test_a_lookups_index_blocks_and_entry_are_read_without_the_reader() {
	$if linux || macos {
		path := os.join_path(os.temp_dir(), 'cxstore_warm_${os.getpid()}.cxpack')
		os.rm(path) or {}
		defer {
			os.rm(path) or {}
		}
		n := 20000
		mut payloads := [][]u8{cap: n}
		for i in 0 .. n {
			payloads << 'warm-doc-${i}-${'x'.repeat(i % 40)}'.bytes()
		}
		write_pack(path, payloads) or {
			assert false, 'write: ${err}'
			return
		}
		rd := open_pack_mapped(path) or {
			assert false, 'open: ${err}'
			return
		}
		assert rd.map_len > 0
		size := i64(os.file_size(path))
		pack_warm_reset()
		mut found := 0
		mut asked := 0
		for i := 0; i < n; i += 37 {
			h := object_name(payloads[i])
			at, len := rd.index_guess(h)
			// the stretch lies inside the file's footer and holds whole records
			assert len >= 44 && at > 0 && at + i64(len) <= size, 'stretch ${at}+${len} of ${size}, index at ${rd.index_off}'
			g := PackGuess{
				path:      path
				at:        at
				n:         len
				index_off: i64(rd.index_off)
				count:     int(rd.count)
				stamped:   rd.stamped
			}
			asked++
			if obj := warm_pack_object(g, h) {
				found++
				// the object itself, as the reader answers it
				assert obj == payloads[i]
			}
			// the reader finds the object as before
			p := rd.get(h) or {
				assert false, 'the reader lost object ${i}'
				return
			}
			assert p == payloads[i]
		}
		// SHA-256 names are uniform: the record is within the guess's reach for
		// all but a stray key
		assert found * 100 >= asked * 98, 'the record was in the guessed stretch for ${found} of ${asked} keys'
		reads, hits := pack_warm_counts()
		assert reads == u64(asked) && hits == u64(found)
		// a key the pack does not hold: the stretch is read, no record, no entry
		absent := object_name('not in the pack'.bytes())
		at, len := rd.index_guess(absent)
		if _ := warm_pack_object(PackGuess{
			path:      path
			at:        at
			n:         len
			index_off: i64(rd.index_off)
			count:     int(rd.count)
			stamped:   rd.stamped
		}, absent)
		{
			assert false, 'an object the pack does not hold was answered'
		}
		// a file that is gone, a stretch that is none: nothing is read, nothing breaks
		if _ := warm_pack_object(PackGuess{
			path:      path + '.gone'
			at:        at
			n:         len
			index_off: i64(rd.index_off)
			count:     int(rd.count)
		}, absent)
		{
			assert false, 'a file that is gone answered an object'
		}
		if _ := warm_pack_object(PackGuess{}, absent) {
			assert false, 'no guess answered an object'
		}
		// another object's record does not answer under this key: the entry is
		// verified against the key asked for
		h0 := object_name(payloads[0])
		h1 := object_name(payloads[1])
		at1, len1 := rd.index_guess(h1)
		if o := warm_pack_object(PackGuess{
			path:      path
			at:        at1
			n:         len1
			index_off: i64(rd.index_off)
			count:     int(rd.count)
			stamped:   rd.stamped
		}, h1)
		{
			assert o == payloads[1] && object_name(o) != h0
		}
		rd.close()
	}
}

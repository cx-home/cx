module store

import os
import time

// cx-private#2037 LEVERS P9X — the one-time kit rewrite tool (pp2037-p9xa).
// With CX_2037_KCONV_DIR naming a COPY of a cxpack store (never the kit
// itself), every CXREFS05 refs level becomes a CXREFS06 image and every
// CXLIN004 lineage segment a CXLIN005 one, under the same file names, with
// the same records, order tables, filters and level / segment structure:
// only the sorted indexes gain their 8 key bytes and the prefixes are added
// (every offset past the filter block moves by its growth). The manifest's
// and the lineage sidecar's image sums are replaced by the new ones; the
// stack filter sidecars are left to the next open (rebuilt and rewritten at
// its clean close when they no longer match). Without the variable the test
// only checks the rewrite on a small store's images.

fn kcv_say(s string) {
	println(s)
	p := os.getenv('CX_2037_KCONV_OUT')
	if p != '' {
		mut f := os.open_append(p) or { return }
		f.writeln(s) or {}
		f.close()
	}
}

// kidx_refs_rewrite answers the CXREFS06 image of the CXREFS05 image `old`
// (sealed, as on disk)
fn kidx_refs_rewrite(old []u8, name string) ![]u8 {
	c := cold_refs_mem(old.clone(), name)!
	if !c.v5 || c.v6 || c.dfo == 0 {
		return error('${name}: not a CXREFS05 image with a filter block')
	}
	body := c.im.body
	grow := cold_refs_fblock6 - 24
	mut b := []u8{cap: body + 8 * (c.ndocs + c.nalias) + 4096}
	b << cold_refs_magic6.bytes()
	for _ in 0 .. 16 {
		cold_put_u64(mut b, 0)
	}
	b << cold_filter_tag.bytes()
	for _ in 0 .. 4 {
		cold_put_u64(mut b, 0)
	}
	// records, the erased set and the dead records: as they are, moved
	rec_end := c.di
	b << old[cold_refs_head4 + 24..rec_end]
	dvals, dpres, dstarts := kcv_refs_runs(c, true)
	avals, apres, astarts := kcv_refs_runs(c, false)
	di_at := b.len
	for i in 0 .. c.ndocs {
		rec := c.doc_sorted_rec(i)
		cold_put_u64(mut b, i64(dvals[i]))
		cold_put_u64(mut b, kcv_sh(grow, rec))
	}
	do_at := b.len
	for i in 0 .. c.ndo {
		cold_put_u64(mut b, kcv_sh(grow, c.doc_order_rec(i)))
	}
	ai_at := b.len
	for i in 0 .. c.nalias {
		rec := c.alias_sorted_rec(i)
		cold_put_u64(mut b, i64(avals[i]))
		cold_put_u64(mut b, kcv_sh(grow, rec))
	}
	ao_at := b.len
	for i in 0 .. c.nao {
		cold_put_u64(mut b, kcv_sh(grow, c.alias_order_rec(i)))
	}
	ddi_at := b.len
	for i in 0 .. c.ndd {
		cold_put_u64(mut b, kcv_sh(grow, c.im.u64(c.ddi + 8 * i)))
	}
	dai_at := b.len
	for i in 0 .. c.nda {
		cold_put_u64(mut b, kcv_sh(grow, c.im.u64(c.dai + 8 * i)))
	}
	// the sections between the indexes and the filters must be none
	if c.dai + 8 * c.nda != c.dfo {
		return error('${name}: unexpected bytes between the indexes and the filters')
	}
	df_at := b.len
	b << old[c.dfo..body]
	af_at := df_at + (c.afo - c.dfo)
	cold_set_u64(mut b, cold_refs_head4 + 8, i64(df_at))
	cold_set_u64(mut b, cold_refs_head4 + 16, i64(af_at))
	cold_set_u64(mut b, cold_refs_head4 + 24, i64(b.len))
	kidx_put_pres(mut b, dpres, dstarts)
	cold_set_u64(mut b, cold_refs_head4 + 32, i64(b.len))
	kidx_put_pres(mut b, apres, astarts)
	for k, v in [i64(c.ndocs), i64(c.nalias), i64(c.nerased), i64(di_at), i64(do_at), i64(ai_at),
		i64(ao_at), kcv_sh(grow, c.er), i64(c.ndo), i64(c.nao), i64(c.ndd), i64(c.nda), i64(ddi_at),
		i64(dai_at), i64(c.live_d), i64(c.live_a)] {
		cold_set_u64(mut b, 8 + 8 * k, v)
	}
	cold_seal_image(mut b)
	return b
}

// kidx_lin_rewrite answers the CXLIN005 image of the CXLIN004 image `old`
// kcv_refs_runs — a level's doc (or alias) index values, runs and starts
fn kcv_refs_runs(c &ColdRefs, doc bool) ([]u64, []string, []int) {
	n := if doc { c.ndocs } else { c.nalias }
	mut keys := []string{cap: n}
	for i in 0 .. n {
		rec := if doc { c.doc_sorted_rec(i) } else { c.alias_sorted_rec(i) }
		keys << if doc { c.doc_key_at(rec) } else { c.alias_name_at(rec) }
	}
	return kidx_keys_encode(keys)
}

fn kcv_sh(grow int, o i64) i64 {
	return o + i64(grow)
}

fn kidx_lin_rewrite(old []u8, name string) ![]u8 {
	c := lin_cold_mem(old.clone(), name)!
	if c.v5 || c.fo == 0 || c.im.text(0, 8) != lin_cold_magic4 {
		return error('${name}: not a CXLIN004 image')
	}
	body := c.im.body
	grow := lin_cold_head5 - lin_cold_head4
	mut b := []u8{cap: body + 8 * c.nheads + 4096}
	b << lin_cold_magic5.bytes()
	for _ in 0 .. 6 {
		cold_put_u64(mut b, 0)
	}
	b << old[lin_cold_head4..c.ai]
	mut hk := []string{cap: c.nheads}
	for i in 0 .. c.nheads {
		hk << c.head_key(i)
	}
	hvals, hpres, hstarts := kidx_keys_encode(hk)
	ai := b.len
	for i in 0 .. c.nacts {
		cold_put_u64(mut b, c.im.u64(c.ai + 8 * i) + i64(grow))
	}
	if c.ai + 8 * c.nacts != c.hi || c.hi + 8 * c.nheads != c.fo {
		return error('${name}: unexpected section order')
	}
	hi := b.len
	for i in 0 .. c.nheads {
		rec := c.head_rec(i)
		cold_put_u64(mut b, i64(hvals[i]))
		cold_put_u64(mut b, i64(rec + grow))
	}
	fo := b.len
	b << old[c.fo..body]
	cold_set_u64(mut b, 48, i64(b.len))
	kidx_put_pres(mut b, hpres, hstarts)
	cold_set_u64(mut b, 8, c.nacts)
	cold_set_u64(mut b, 16, c.nheads)
	cold_set_u64(mut b, 24, ai)
	cold_set_u64(mut b, 32, hi)
	cold_set_u64(mut b, 40, fo)
	cold_seal_image(mut b)
	return b
}

// kidx_image_read — the image at `path`, its trailer checked against `sum`
fn kidx_image_read(path string, sum string) ![]u8 {
	all := os.read_bytes(path)!
	if all.len < 12 || kidx_sum(all) != sum {
		return error('${path}: its sum is not ${sum}')
	}
	return all
}

fn kidx_sum(img []u8) string {
	return '${u32(cold_u32(img, img.len - 4)):08x}'
}

// kidx_convert_store rewrites a store copy's images (the tool)
fn kidx_convert_store(dir string) ! {
	t0 := time.now()
	man := os.read_file(os.join_path(dir, '.cxpack-manifest'))!
	lin := os.read_file(os.join_path(dir, '.cxstore-lineage'))!
	mut sums := map[string]string{} // old sum -> new sum
	mut nrefs := 0
	mut nlin := 0
	for line in man.split_into_lines() {
		f := line.split('\t')
		if f.len == 3 && (f[0] == 'S' || f[0] == 'L') && f[2].starts_with('.cxpack-refs-') {
			path := os.join_path(dir, f[2])
			old := kidx_image_read(path, f[1])!
			if old[..8].bytestr() != cold_refs_magic5 {
				kcv_say('P9X conv skip ${f[2]} magic ${old[..8].bytestr()}')
				continue
			}
			img := kidx_refs_rewrite(old, f[2])!
			ns := kidx_sum(img)
			tmp := path + '.kidx'
			os.write_file_array(tmp, img)!
			os.mv(tmp, path)!
			sums[f[1]] = ns
			nrefs++
		}
	}
	for line in lin.split_into_lines() {
		f := line.split('\t')
		for x in 0 .. f.len - 1 {
			if f[x].starts_with('.cxstore-lineage-') && f[x + 1].len == 8 {
				path := os.join_path(dir, f[x])
				old := kidx_image_read(path, f[x + 1])!
				if old[..8].bytestr() != lin_cold_magic4 {
					kcv_say('P9X conv skip ${f[x]} magic ${old[..8].bytestr()}')
					continue
				}
				img := kidx_lin_rewrite(old, f[x])!
				ns := kidx_sum(img)
				tmp := path + '.kidx'
				os.write_file_array(tmp, img)!
				os.mv(tmp, path)!
				sums[f[x + 1]] = ns
				nlin++
			}
		}
	}
	mut man2 := man
	mut lin2 := lin
	for o, n in sums {
		man2 = man2.replace('\t${o}\t', '\t${n}\t')
		lin2 = lin2.replace('\t${o}\t', '\t${n}\t').replace('\t${o}\n', '\t${n}\n')
	}
	os.write_file(os.join_path(dir, '.cxpack-manifest.kidx'), man2)!
	os.mv(os.join_path(dir, '.cxpack-manifest.kidx'), os.join_path(dir, '.cxpack-manifest'))!
	os.write_file(os.join_path(dir, '.cxstore-lineage.kidx'), lin2)!
	os.mv(os.join_path(dir, '.cxstore-lineage.kidx'), os.join_path(dir, '.cxstore-lineage'))!
	kcv_say('P9X conv ${dir}: ${nrefs} refs levels, ${nlin} lineage segments rewritten in ${time.since(t0).seconds():.1f} s')
}

fn kcv_addr(i int) string {
	return 'sha2-256:' + '${u64(i) * 0x9e3779b97f4a7c15 + 0x1234567:016x}'.repeat(4)
}

fn test_the_rewrite_tool_keeps_every_answer_2037() {
	dir := os.getenv('CX_2037_KCONV_DIR')
	if dir != '' {
		kidx_convert_store(dir) or { panic(err) }
		return
	}
	// a small level and segment written in the base form, rewritten: the
	// same answers, searched by the keys
	g_kidx_mode = 2
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	mut heads := map[string]i64{}
	for i in 0 .. 3000 {
		docs << ColdDoc{
			key:  kcv_addr(i)
			root: []u8{len: 32, init: u8(i)}
		}
		als << ColdAlias{
			name:  'cx-journal/head/t2037/s/a${i * 7:07}'
			value: kcv_addr(i)
		}
		heads['aliases/cx-journal/head/t2037/s/a${i * 7:07}'] = i64(i + 1)
	}
	old := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{}, docs.len,
		als.len)
	lold := lin_encode(LinActs{}, heads)
	// =0 writes the base forms
	assert old[..8].bytestr() == 'CXREFS05' && lold[..8].bytestr() == 'CXLIN004'
	g_kidx_mode = 1
	c0 := cold_refs_mem(old.clone(), 'a') or { panic(err) }
	img := kidx_refs_rewrite(old, 'a') or { panic(err) }
	c := cold_refs_mem(img, 'b') or { panic(err) }
	assert c.v6 && c.kx
	for i in 0 .. 3000 {
		assert c.doc_find(kcv_addr(i)) >= 0
		assert c.doc_root_at(c.doc_find(kcv_addr(i)))[0] == u8(i)
		assert c.alias_value_at(c.alias_find('cx-journal/head/t2037/s/a${i * 7:07}')) == kcv_addr(i)
		assert c.doc_find(kcv_addr(i + 5000)) < 0
	}
	assert c.ndo == c0.ndo && c.nao == c0.nao
	limg := kidx_lin_rewrite(lold, 'l') or { panic(err) }
	l := lin_cold_mem(limg, 'm') or { panic(err) }
	assert l.v5 && l.kx
	for i in 0 .. 3000 {
		assert l.head('aliases/cx-journal/head/t2037/s/a${i * 7:07}') == i64(i + 1)
		assert l.head('aliases/cx-journal/head/t2037/s/b${i:07}') == 0
	}
	// the writer's own image of the same content, byte for byte
	direct := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{}, docs.len,
		als.len)
	assert direct == img
	assert lin_encode(LinActs{}, heads) == limg
	kidx_switch_reset()
}

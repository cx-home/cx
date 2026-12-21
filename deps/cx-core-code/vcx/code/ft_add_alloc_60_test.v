module code

import cx

// ft_add_alloc_60_test.v — cx-home/cx-platform-store#60: a put to a store with
// the text index (serve.cx's ft-index) appends its document to the compact
// Index (ft_index_add), and that append allocated ~15.9 KB for a 185-byte
// document, a third of the put's garbage, whose GC cycles are half of
// write-4's whole-server stalls. doc_build tokenized each field's words twice
// (the joined default text, then the field), ft_segment built a rune array of
// the text and one per token, and post_add a map of a list per term.
//
// The ref_ functions are the slot streams and the postings as they were built
// before the fix: the new ones must answer the same streams and write the same
// postings bytes.

fn ref_ft_segment(text string) []string {
	mut out := []string{}
	runes := text.runes()
	mut cur := []rune{}
	for i, r in runes {
		if ft_is_word_rune(r) {
			cur << r
		} else if r == `'` && cur.len > 0 && i + 1 < runes.len && ft_is_word_rune(runes[i + 1]) {
			cur << r
		} else if (r == `.` || r == `,`) && cur.len > 0 && i + 1 < runes.len
			&& ft_is_digit_rune(runes[i + 1]) && ft_is_digit_rune(cur[cur.len - 1]) {
			cur << r
		} else {
			if cur.len > 0 {
				out << cur.string()
				cur = []rune{}
			}
		}
	}
	if cur.len > 0 {
		out << cur.string()
	}
	return out
}

// ref_doc_slots: the default stream from the joined text, each field's from
// its own text (doc_build before the fix, every field kept)
fn ref_doc_slots(doc cx.Node, p FtPipeline) ([]string, map[string][]string) {
	default_text, field_texts := ft_doc_field_texts(doc)
	slots := ft_run_pipeline_slots(ref_ft_segment(default_text), p)
	mut fs := map[string][]string{}
	for fname, ftext in field_texts {
		fs[fname] = ft_run_pipeline_slots(ref_ft_segment(ftext), p)
	}
	return slots, fs
}

fn ref_post_add(mut c FtCompact, di int, nums []int) []int {
	mut order := []int{}
	mut pos := map[int][]int{}
	for i, n in nums {
		if n == 0 {
			continue
		}
		if n !in pos {
			order << n
			pos[n] = []int{}
		}
		pos[n] << i
	}
	for n in order {
		ps := pos[n]
		last := c.plast[n]
		ftc_uv(mut c.post[n], u64(if last < 0 { di } else { di - last }))
		ftc_uv(mut c.post[n], u64(ps.len))
		mut prev := 0
		for k, p in ps {
			ftc_uv(mut c.post[n], u64(if k == 0 { p } else { p - prev }))
			prev = p
		}
		c.plast[n] = di
	}
	return order
}

const fa_texts = [
	"[doc id=d1 lat=1.000 lon=1.000 [status open] [title 'amber basin cedar delta'] [body 'ember fjord grove heath inlet jetty knoll ledge marsh nook'] [t s=d1 p=cites o=d0000001]]",
	"[doc [title \"don't stop: it's 1,234.56 and 7.5% at 3,000\"] [body 'The QUICK brown foxes were running, quickly. 12,a ,5 x.9'] [title 'again the title'] 'a loose text child' [empty]]",
	"[doc 'plain text only, no fields; rock\\'n\\'roll ... 4.0.1 v2.3.x']",
	"[doc [title 'naïve café — Zürich straße'] [body 'mixed ascii and ünïcödé; 1,5 € and the 3.14159 thing'] [note [p 'nested one'] [p 'nested two']]]",
	"[doc [a ''] [b ' '] [c \"'\"] [d '.,.'] [e \"x' y'z 'q\"]]",
	"[doc]",
]

fn fa_pipeline() FtPipeline {
	return FtPipeline{
		language:       'en'
		stem_lang:      'en'
		stopwords_mode: 'default'
		min_token_len:  2
	}
}

fn test_the_slot_streams_are_the_ones_the_double_tokenization_built() {
	strs := ['', ' ', "don't", "it's 1,234.56", 'a.b,c 1.2.3 1,,2', "x' 'y", 'end.', '9,', 'naïve café 1,5',
		'ABC def', "rock'n'roll", 'tab\there\nnewline']
	for s in strs {
		assert ft_segment(s) == ref_ft_segment(s), 'ft_segment(${s})'
	}
	p := fa_pipeline()
	for auto in [true, false] {
		for t in fa_texts {
			doc := (cx.parse(t) or { panic('parse ${t}') }).elements[0]
			mut idx := &FtIndex{
				fields_auto: auto
				field_set:   if auto { map[string]bool{} } else { {
						'title': true
						'note':  true
					} }
			}
			for lean in [false, true] {
				fdoc := idx.doc_build(doc, 1, p, lean)
				slots, fs := ref_doc_slots(doc, p)
				assert fdoc.slots == slots, 'default stream of ${t}'
				mut kept := []string{}
				for fname, fslots in fs {
					if auto || fname in ['title', 'note'] {
						kept << fname
						assert fdoc.field_slots[fname] or { []string{} } == fslots, 'field ${fname} of ${t}'
						if !lean {
							assert fdoc.field_tokens[fname] or { []string{} } == ft_slots_compact(fslots)
						}
					}
				}
				assert fdoc.field_slots.keys() == kept, 'the fields of ${t}, in document order'
				if !lean {
					assert fdoc.tokens == ft_slots_compact(slots)
				}
			}
		}
	}
}

fn test_the_postings_bytes_are_the_ones_the_map_wrote() {
	mut a := &FtCompact{}
	mut b := &FtCompact{}
	for c in [a, b] {
		mut cc := unsafe { c }
		cc.terms << ''
		cc.post << []u8{}
		cc.plast << -1
		for _ in 0 .. 12 {
			cc.terms << 't'
			cc.post << []u8{}
			cc.plast << -1
		}
	}
	docs := [[1, 2, 0, 1, 3, 3, 3, 0], []int{}, [0, 0], [4], [5, 1, 5, 1, 5, 12, 12], [2, 2, 2, 2]]
	for di, nums in docs {
		oa := a.post_add(di * 3, nums)
		ob := ref_post_add(mut b, di * 3, nums)
		assert oa == ob, 'the distinct terms of place ${di}'
		assert a.post == b.post, 'the postings after place ${di}'
		assert a.plast == b.plast, 'plast after place ${di}'
	}
}

fn test_a_compact_append_of_a_write_document_allocates_under_6_kb() {
	idx_node := ft_build_compact_index(FtBuildOpts{})
	mk := fn (i int) cx.Node {
		t := "[doc id=d${i} lat=1.000 lon=1.000 [status open] [title 'amber basin cedar delta'] [body 'ember fjord grove heath inlet jetty knoll ledge marsh nook'] [t s=d${i} p=cites o=d0000001]]"
		return (cx.parse(t) or { panic('p') }).elements[0]
	}
	for i in 0 .. 2000 {
		ft_index_add(idx_node, mk(i)) or { panic('add') }
	}
	k := 1000
	mut docs := []cx.Node{cap: k}
	for i in 0 .. k {
		docs << mk(2000 + i)
	}
	a0 := gc_total_allocated()
	for d in docs {
		ft_index_add(idx_node, d) or { panic('add') }
	}
	per := (gc_total_allocated() - a0) / u64(k)
	assert per <= 6000, 'a compact append of a 185-byte document allocated ${per} B'
}

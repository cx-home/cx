// vtest retry: 0
@[has_globals]
module store

// journal_append_all_page_mem_125_test.v — https://github.com/cx-home/v/issues/125 V10
// (design-v125d 15:01 ET 12-15): what one append-all page keeps of the heap beyond its answer.
//   (1) a batch the run lane takes reserves no document preps (red: 1,000 x sizeof(PutPrep) =
//       88,000 bytes a page, never filled); the classic form still reserves its own;
//   (2) a kept answer keeps its entries' addresses, not the page's payload text (red: an
//       address and its text were carved from one block, so the answer kept both);
//   (3) the answer's bytes are the entry-by-entry form's, and each address is its text's.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

__global g_jpm_kept = []cx.Node{}

const jpm_page = 1000
const jpm_text = 600 // bytes of one record's name: ~0.65 MB of payload text a page

fn jpm_open(url string) cx.Node {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url),
		cx.mk_string('tenant-1')]) or { panic('open ${url}') }
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jpm_events(from int) []cx.Node {
	name := 'n'.repeat(jpm_text)
	mut evs := []cx.Node{cap: jpm_page}
	for i in from .. from + jpm_page {
		evs << (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [name "${name}"]]]') or {
			panic('parse')
		}).elements[0]
	}
	return evs
}

@[noinline]
fn jpm_add(j cx.Node, evs []cx.Node) cx.Node {
	at := [cx.mk_entry('actor', cx.mk_string('service:all')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability',
			cx.mk_string('none'))]
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs),
		cx.mk_map(at)]) or { panic('append-all') }
	assert !is_err_value(r), render_canonical(r)
	return r
}

@[noinline]
fn jpm_live() i64 {
	gc_collect()
	gc_collect()
	return i64(gc_heap_usage().total_bytes)
}

// jpm_add_kept — a page whose answer only g_jpm_kept holds: run on a thread of its own, so that
// no word the call leaves on a stack names the answer after it
fn jpm_add_kept(j cx.Node, evs []cx.Node) {
	g_jpm_kept = [jpm_add(j, evs)]
}

// jpm_held — the live bytes that go when a page's answer goes, its events kept throughout
fn jpm_held(j cx.Node, evs []cx.Node) i64 {
	t := spawn jpm_add_kept(j, evs)
	t.wait()
	with_answer := jpm_live()
	g_jpm_kept = []cx.Node{}
	return with_answer - jpm_live()
}

fn jpm_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_jpm125_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

fn test_a_lane_batch_reserves_no_document_preps_125() {
	root := jpm_root('preps')
	g_jrn_run_lane = true
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jpm_open('file://${root}/s')
	p0 := g_jrn_all_prep_b
	jpm_add(j, jpm_events(1))
	lane := g_jrn_all_prep_b - p0
	println('V10-125 preps reserved by a lane page: ${lane} B')
	// the control: the classic form fills its preps, and the counter sees them
	g_jrn_run_lane = false
	c := jpm_open('file://${root}/c')
	p1 := g_jrn_all_prep_b
	jpm_add(c, jpm_events(1))
	classic := g_jrn_all_prep_b - p1
	assert classic >= u64(jpm_page) * sizeof(PutPrep), 'the classic form reserved ${classic} B: the counter does not count'
	assert lane == 0, 'a page the run lane takes reserved ${lane} B of document preps'
}

fn test_a_kept_answer_does_not_keep_the_payload_text_125() {
	$if !vgc ? {
		return
	}
	root := jpm_root('text')
	g_jrn_run_lane = true
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jpm_open('file://${root}/s')
	evs := jpm_events(1)
	jpm_add(j, evs) // the journal's own buffers made
	mut held := []i64{}
	for _ in 0 .. 5 {
		held << jpm_held(j, evs)
	}
	text := i64(jpm_page) * jpm_text
	println('V10-125 live bytes a kept answer holds (its events kept apart): ${held} B; payload text a page >= ${text} B')
	// an entry is ~640 bytes, its address and hashes ~72 each; with the text a kept answer held
	// ~1,690 bytes a record, without it ~950
	// (the most of the rounds: a word left on a stack may keep part of an answer past its
	// letting go, and that round reads too little — never too much)
	mut h := i64(0)
	for x in held {
		h = if x > h { x } else { h }
	}
	assert h > i64(jpm_page) * 600, 'the answer was not let go: ${held}'
	assert h < i64(jpm_page) * 1300, 'a kept answer holds ${h} B: the page\'s payload text (>= ${text} B) with it'
}

fn test_the_answer_is_the_entry_by_entry_forms_125() {
	root := jpm_root('bytes')
	g_jrn_run_lane = true
	exp := g_jrn_run_exp
	defer {
		g_jrn_run_lane = false
		g_jrn_run_exp = exp
		os.rmdir_all(root) or {}
	}
	evs := jpm_events(1)
	a := jpm_add(jpm_open('file://${root}/a'), evs)
	g_jrn_run_exp = exp | 16 | 8
	b := jpm_add(jpm_open('file://${root}/b'), evs)
	assert render_canonical(a) == render_canonical(b), 'the page answer differs from the entry-by-entry one'
	for i, e in store_seq_items(a) {
		for at in e.element().attrs {
			if at.name == 'payload' {
				want := cx.cx_text_hash(render_canonical(evs[i])) or { panic('hash') }
				assert render_canonical(e).contains(want), 'entry ${i}: the address is not its text\'s'
			}
		}
	}
}

module store
import code {
	FtBuildOpts,
	FtPipeline,
	FtSearchOpts,
	ft_build_index,
	ft_index_of,
	ft_int_arg,
	ft_query_arg,
	ft_query_shape_err,
	ft_search_impl,
	ft_tokenize_full,
	render_scalar,
}

import cx
import cxstore
import os

// Stored full-text index for cxstore documents (issue #86 — upgrade ft from
// per-call to stored). Reuses the stdlib_ft tokenizer (segment → case-fold →
// stopword removal → Porter2 stem) so a stored index matches per-call ft
// semantics. The index maps token → store keys (an inverted index); it is a
// derived accelerator — rebuildable by walking the repo's documents, persisted
// as a sidecar TSV for warm start. Lives in module `code` to reuse the private
// tokenizer; operates over a cxstore.Repo.

struct StoredFtIndex {
mut:
	postings map[string][]string // token → store keys (insertion order, unique)
}

// store_ft_pipeline is the default tokenization pipeline (English, case-folded,
// stopworded, Porter2-stemmed) — the ft default surface.
fn store_ft_pipeline() FtPipeline {
	return FtPipeline{
		language:       'en'
		case_sensitive: false
		stem_lang:      'en'
		stopwords_mode: 'default'
		stopwords_set:  map[string]bool{}
		min_token_len:  1
	}
}

// store_ft_collect gathers the searchable text of a node — attribute values and
// scalar/text leaf values (not structural element names).
fn store_ft_collect(n cx.Node, mut out []string) {
	match n.kind() {
		.element {
			e := n.element()
			for a in e.attrs {
				out << cx.scalar_value_str_public(a.value)
			}
			for c in e.items {
				store_ft_collect(c, mut out)
			}
		}
		.scalar_node {
			out << render_scalar(n.scalar_node())
		}
		.text_node {
			out << n.text_node().value
		}
		// A stored document's content can be any CXDM value, not just an
		// element tree: a map, an array or a sequence each hold searchable
		// leaves. Without these arms such a document contributed ZERO terms
		// and was unfindable. RULED: RP-3 (#1206) surfaced it for maps — an
		// evaluated `{k: v}` used to be an ELEMENT and took the arm above —
		// but the gap was already real for every `cx:parse`-produced value.
		// Map KEYS index alongside their values: a key is content here, the
		// way an attribute name's VALUE is (element names stay structural).
		.map_node {
			for e in n.map_node().entries() {
				out << e.key_str()
				if !e.is_decl() {
					store_ft_collect(e.value, mut out)
				}
			}
		}
		.array_node {
			for it in n.array_node().items {
				store_ft_collect(it, mut out)
			}
		}
		.sequence_node {
			for it in n.sequence_node().items {
				store_ft_collect(it, mut out)
			}
		}
		else {}
	}
}

// build_store_ft (re)builds the inverted index by walking every stored document.
fn build_store_ft(repo &cxstore.Repo) StoredFtIndex {
	mut ix := StoredFtIndex{}
	p := store_ft_pipeline()
	for key in repo.list() {
		doc := repo.get_doc(key) or { continue }
		mut parts := []string{}
		for el in doc.elements {
			store_ft_collect(el, mut parts)
		}
		tokens := ft_tokenize_full(parts.join(' '), p)
		mut seen := map[string]bool{}
		for t in tokens {
			if t in seen {
				continue
			}
			seen[t] = true
			if t !in ix.postings {
				ix.postings[t] = []string{}
			}
			ix.postings[t] << key
		}
	}
	return ix
}

// search returns the store keys of documents matching ALL query terms (AND),
// tokenizing the query with the same pipeline used to build the index.
fn (ix &StoredFtIndex) search(query string) []string {
	qtokens := ft_tokenize_full(query, store_ft_pipeline())
	if qtokens.len == 0 {
		return []string{}
	}
	first := ix.postings[qtokens[0]] or { return []string{} }
	mut result := first.clone()
	for i := 1; i < qtokens.len; i++ {
		postings := ix.postings[qtokens[i]] or { return []string{} }
		mut next := []string{}
		for k in result {
			if k in postings {
				next << k
			}
		}
		result = next.clone()
	}
	return result
}

fn (ix &StoredFtIndex) save(path string) ! {
	mut lines := []string{}
	for tok, keys in ix.postings {
		for k in keys {
			lines << '${tok}\t${k}'
		}
	}
	os.write_file(path, lines.join('\n') + '\n')!
}

fn load_store_ft(path string) !StoredFtIndex {
	mut ix := StoredFtIndex{}
	content := os.read_file(path)!
	for line in content.split_into_lines() {
		if line.trim_space() == '' {
			continue
		}
		parts := line.split('\t')
		if parts.len != 2 {
			continue
		}
		if parts[0] !in ix.postings {
			ix.postings[parts[0]] = []string{}
		}
		ix.postings[parts[0]] << parts[1]
	}
	return ix
}

// ── the [$ft:search-store] verb (I3: moved here from stdlib_ft.v) ────────────

// ft_search_store builds an index from a Store's docs and searches it
// (ft spec §3.3). Resolves the Store handle directly through the shared
// store registry rather than re-entering CX. Ring 2: it touches Store
// handles, so it cannot live in the Ring-1 ft pack — the verb name
// dispatches through the I3 registry (ring2_register.v), which the
// stdlib chain probes before the ft pack.
fn ft_search_store(args []cx.Node) ?cx.Node {
	limit := if args.len > 2 { ft_int_arg(args[2], 10) } else { 10 }
	return ft_search_store_run(args, FtStoreSearch{
		limit: limit
	})
}

// ft_search_store_with_opts is [$ft:search-store-with-opts STORE QUERY OPTS]
// (ft.md §3.3): search-with-opts's options (§3.2) read against the store's
// Index — the stored one (store.md §6.9) or the per-call build.
fn ft_search_store_with_opts(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return none
	}
	return ft_search_store_run(args[..2], FtStoreSearch{
		opts:     args[2]
		has_opts: true
	})
}

// FtStoreSearch is one store search's shape: a limit (search-store) or an
// options map (search-store-with-opts).
struct FtStoreSearch {
	limit    int
	opts     cx.Node
	has_opts bool
}

fn (f FtStoreSearch) on(idx_node cx.Node, query cx.Node) ?cx.Node {
	if f.has_opts {
		return code.ft_search_with_opts(idx_node, query, f.opts, '[\$ft:search-store-with-opts]')
	}
	idx := ft_index_of(idx_node)?
	return ft_search_impl(idx, query, FtSearchOpts{
		limit: f.limit
	})
}

fn ft_search_store_run(args []cx.Node, f FtStoreSearch) ?cx.Node {
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	query := ft_query_arg(args[1]) or { return ft_query_shape_err(args[1]) }
	if ms.placed {
		// distributed_store.md §5.5 Ranked text: a store over groups
		mut pm := ms
		return store_placed_ft(mut pm, query, f)
	}
	// store.md §6.9: a cx-store:// handle searches on the daemon, against the
	// mount's own Index (the wire's ft-search op, store_ft_wire.v)
	if store_remote_active(ms) && service_scheme(ms.remote.scheme) {
		return store_remote_ft_search(ms.remote, query, f)
	}
	// store.md §6.9: a store with the stored index answers from it, caught
	// up with the puts and deletes since the last search
	if ms.ft_ix != unsafe { nil } && !store_remote_active(ms) {
		mut fx := unsafe { ms.ft_ix }
		fx.catch_up(ms) or {
			return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ft index: ${err.msg()}')
		}
		return f.on(fx.idx, query)
	}
	mut docs := []cx.Node{}
	for h in store_root_keys(ms) {
		if store_root_is_blob(ms, h) {
			// ft.md §3.3: the index is over [$store:iter-docs], which yields
			// structured documents only (store F1'); an opaque blob is no
			// document, so it is never a hit (cx-private#1803 item 2).
			continue
		}
		// Route through the doc abstraction so full-text search works on EVERY
		// backend — the object-graph stores (cxpack/cxobj/mem-subtree) keep docs in
		// the object graph, not the flat `docs` map (which is empty for them).
		text := store_doc_text(ms, h) or {
			if fe := store_read_skip(ms) {
				return fe
			}
			continue
		}
		docs << store_decode_doc(text)
	}
	return f.on(ft_build_index(docs, FtBuildOpts{}), query)
}

// store_ft_ring2_builtin claims the store-coupled ft verb name on the
// I3 registry's env-free chain.
fn store_ft_ring2_builtin(name string, args []cx.Node) ?cx.Node {
	if name == 'ft-search-store' {
		return ft_search_store(args)
	}
	if name == 'ft-search-store-with-opts' {
		return ft_search_store_with_opts(args)
	}
	return none
}

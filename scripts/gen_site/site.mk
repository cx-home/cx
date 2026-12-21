# scripts/gen_site/site.mk — Make integration for cxhome.org, the ONE site
# (RULED: RS-28, D57a, D58a, RS-30, D86b, D51d).
#
# Spliced into the top-level Makefile via `-include`, after the guide and the
# LLM layer it assembles. Provides:
#
#   site              Build the guide (`make guide`), then assemble the site into
#                     site/ (gitignored) with publish.sh's old map — the guide at
#                     the root (its home page as guide.html), the landing page
#                     as index.html, docs/llm/ under llm/ with llms.txt and
#                     llms-full.txt at the root too, the dev/ door, install, CNAME
#                     and .nojekyll. The Pages workflow
#                     (.github/workflows/site.yml) uploads exactly this directory.
#   site-check        Render the guide through guide-render-gate (so it can run
#                     inside `make test`'s -j block beside that step without two
#                     renders writing docs/guide/ at once), assemble, and list
#                     site/ against docs-src/site/manifest.cxd: a declared file
#                     missing, or an assembled file no line declares, fails it.
#   site-index        Regenerate the landing page docs/index.html (tracked) from
#                     docs-src/site/index.md, after `make guide` (the page wears
#                     the guide's sidebar, HOME-1). `make docs` runs it.
#   site-index-check  The landing page's DRIFT step: every cited fixture replayed
#                     and verified, every link on the page a file the manifest
#                     declares, and the committed page byte-identical to a fresh
#                     generation. `make docs-check` runs it.
#   test-landing-run  (top-level Makefile, opt-in like the playground's browser
#                     gates) the landing's running example in headless Chrome
#                     against the assembled site.
#
# The playground's wasm engine is not built here: `make guide` copies dist/wasm/
# when it exists and says so when it does not (emcc builds it: `make guide-wasm`).
# site-check lists its five files as declared-but-optional, and as REQUIRED
# under CX_SITE_REQUIRE_WASM=1, which the Site workflow sets once its pinned
# emsdk has built them (PLAY-1; docs-src/site/manifest.cxd's required-when=).

SITE_GEN    := scripts/gen_site
SITE_CX_BIN := $(CURDIR)/deps/cx-core-code/vcx/target/cx
SITE_CAPS   := --allow-read --allow-write --allow-subprocess --allow-env

ifeq ($(SITE_SKIP_CX_BUILD),)
  SITE_CX_DEP := $(SITE_CX_BIN)
else
  SITE_CX_DEP :=
endif

.PHONY: site site-check site-index site-index-check report-card report-card-check report-card-scores

# private_links.cx (cx-private#2131): every link into a private component
# repository becomes its public copy under cx-home/cx's deps/<repo>/, or loses
# the link (issue, pull, commit) — right after the assembly, its case table
# first. site-check runs the same two lines, so a site that ships is mapped.
# site_assemble.cx removes site/ and writes it again: the assembly runs under the
# docs-tree lock, as do nav-shape-check and test-site-phone-width, which make it
# and read it (side by side in the gate they raced: 'remove-tree site', TRAINs 472
# and 473). site-tree-lock-check reads that each of the three is locked.
.PHONY: site-locked site-tree-lock-check
site: guide
	@$(DOCS_TREE_LOCK) $(MAKE) --no-print-directory site-locked

site-locked:
	@$(SITE_CX_BIN) --allow-read --allow-write --allow-subprocess $(SITE_GEN)/site_assemble.cx
	@$(SITE_CX_BIN) --allow-read --allow-write $(SITE_GEN)/private_links.cx --self-test >/dev/null
	@$(SITE_CX_BIN) --allow-read --allow-write $(SITE_GEN)/private_links.cx

site-tree-lock-check:
	@$(SITE_CX_BIN) --allow-read --allow-env $(SITE_GEN)/site_tree_lock_check.cx

# site-check and site-index-check render docs/guide/ and read it under
# the docs-tree lock (scripts/tree_lock.cx) (the Makefile's guide-render-gate note): the
# post-merge flow runs them beside guide-render-gate as separate makes.
.PHONY: site-check-locked site-index-check-locked
site-check: build-vcx
	@$(DOCS_TREE_LOCK) $(MAKE) --no-print-directory site-check-locked

site-check-locked: guide-render-gate-locked
	@$(SITE_CX_BIN) --allow-read --allow-write --allow-subprocess $(SITE_GEN)/site_assemble.cx
	@$(SITE_CX_BIN) --allow-read --allow-write $(SITE_GEN)/private_links.cx --self-test
	@$(SITE_CX_BIN) --allow-read --allow-write $(SITE_GEN)/private_links.cx
	@$(SITE_CX_BIN) --allow-read --allow-write --allow-env $(SITE_GEN)/site_assemble.cx --check
	@# #1418: the assembled site's own pages (the landing, the LLM and
	@# developer doors) carry the theme chrome too; guide-render-gate read
	@# docs/guide/ and the stylesheet.
	@$(SITE_CX_BIN) --allow-read --allow-write --allow-env scripts/gen_guide/theme_check.cx --pages site --pages site/llm --pages site/dev

# HOME-1: the landing page wears the guide's sidebar, read from
# docs/guide/index.html as `make guide` rendered it — so the render comes
# first: `guide` before the write, `guide-render-gate` before the drift check
# (the same order site-check keeps, so the two never read a half-written
# docs/guide/ inside `make test`'s -j block).
site-index: $(SITE_CX_DEP) guide
	@CX_BIN="$(SITE_CX_BIN)" $(SITE_CX_BIN) $(SITE_CAPS) $(SITE_GEN)/site_build.cx

site-index-check: $(SITE_CX_DEP) build-vcx
	@$(DOCS_TREE_LOCK) $(MAKE) --no-print-directory site-index-check-locked

site-index-check-locked: guide-render-gate-locked
	@CX_BIN="$(SITE_CX_BIN)" $(SITE_CX_BIN) $(SITE_CAPS) $(SITE_GEN)/site_build.cx --check

# The report card (cx-private#2030): every head-to-head match cx is measured
# in, one data file (docs-src/site/report-card.cxd), rendered to the tracked
# docs/report-card.html that the assembly serves as report-card.html.
# report-card-check refuses a category outside the four, a match with no id,
# a duplicate id, a word outside the five, a match with no evidence
# pointer, and a committed
# page that is not the fresh render. `make docs-check` runs it.
# cx-private#2056: a row reading ahead, parity or behind carries its
# provenance or the build is refused naming it; a language-interpreted row
# whose command does not set CX_NATIVE=0 is refused; superseded rows collapse
# and enter no count. CARD-WORDS-1 (operator, 11-20): every match and row reads
# ahead, parity, behind, error or not-measured; an error row names its failed
# run; a row whose ratio reads another word under TOL-1 is refused; the summary
# counts every word separately. report_card_selftest.cx proves those rules on
# synthetic data before the live check. (The one-time debt marker
# report_card_debt.cx retired with CARD-WORDS-1: its grace ended 11-19.)
report-card: $(SITE_CX_DEP)
	@$(SITE_CX_BIN) --allow-read --allow-write --allow-subprocess $(SITE_GEN)/report_card.cx

# CARD-SCORE-1 (operator 11-21): the scores at the top of the card — per
# reference pair the geometric mean of cx / reference over its ahead, parity
# and behind rows (time, memory, all) — printed as plain text by the same def
# the page renders, so the dispatcher's tick reads the card's own numbers.
report-card-scores: $(SITE_CX_DEP)
	@$(SITE_CX_BIN) --allow-read --allow-write $(SITE_GEN)/report_card.cx scores

report-card-check: $(SITE_CX_DEP)
	@$(SITE_CX_BIN) --allow-all $(SITE_GEN)/report_card_selftest.cx
	@$(SITE_CX_BIN) --allow-all $(SITE_GEN)/report_card_stamp_selftest.cx
	@$(SITE_CX_BIN) --allow-read --allow-write --allow-subprocess $(SITE_GEN)/report_card.cx --check

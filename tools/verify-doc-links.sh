#!/usr/bin/env bash
# tools/verify-doc-links.sh — every relative markdown link must
# resolve to an existing file in the repo.
#
# Usage:
# tools/verify-doc-links.sh README.md
# tools/verify-doc-links.sh docs/

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SITE_MANIFEST="$ROOT/docs-src/site/manifest.cxd"

TARGETS=()
for arg in "$@"; do
 if [ -d "$arg" ]; then
 # .cxd sources carry the same [label](path) links in their prose bodies —
 # the 2026-08-20 #826 verification found three dead repo paths this gate
 # structurally could not see because it scanned *.md only. Example blocks
 # rarely contain ](…) shapes and the path filter below drops non-paths,
 # so the same extraction applies.
 while IFS= read -r f; do TARGETS+=("$f"); done < <(find "$arg" \( -name "*.md" -o -name "*.cxd" \) -not -path "*/node_modules/*" -not -path "*/.git/*" -not -path "*/_archive/*")
 elif [ -f "$arg" ]; then
 TARGETS+=("$arg")
 fi
done

if [ ${#TARGETS[@]} -eq 0 ]; then
 echo "Usage: $0 FILE.md [FILE.md ...]"
 echo " or: $0 DIR/"
 exit 2
fi

PASS=0
FAIL=0
FAIL_DETAILS=()

# Extract `](RELATIVE)` links. Ignore http(s):// and mailto: and fragment-only.
# Fenced code blocks and inline code spans are stripped first — text inside
# them renders literally, so `[text](url)` examples and code like
# `Project[User](doc.Filter(...))` are not links.
#
# Code-span stripping is WHOLE-FILE, not per line (#837). A code span may
# wrap across a newline — CommonMark allows it, and CX prose does it often
# because bracketed element spans are long:
#
#     A **substrate-provided PURE projection** `[sequence entry] → [sequence
#     entry]`, parameterized by `(tx-position, valid-instant)`, composed
#
# Stripped line by line, the first line has an ODD number of backticks, so
# nothing matches there; on the second line the stripper pairs the SPAN'S
# CLOSING backtick with the next opening one and removes the text between
# them — leaving `entry](tx-position, valid-instant)` and inventing a link
# that does not exist in the source. That false positive is expensive:
# The release flow runs this gate (its phase 1, scripts/tag_release.cx) and must refuse to publish on a red one.
#
# Slurping alone is not enough either. A code span is delimited by a RUN of
# backticks and closed by a run of the SAME length (CommonMark), so `code.md`'s
# eight ``double-backtick`` spans — among 9,235 single ones — read as two
# adjacent spans under a naive `[^`]*` and desynchronise every span after
# them. That produced seven MORE invented links, not fewer.
#
# The rule below is the CommonMark one: an opening run that is maximal (no
# backtick either side), then the shortest text up to a closing run of the
# same length, equally maximal. Verified over all 118 approved specs: zero
# broken links, where the previous two spellings reported one and seven
# phantoms respectively.
for file in "${TARGETS[@]}"; do
 file_dir=$(dirname "$file")
 # .cxd sources render into docs/guide/*.html — their relative links are
 # authored for THAT location, so resolve them there, not at the source.
 case "$file" in
 *.cxd) file_dir="$ROOT/docs/guide" ;;
 esac
 while IFS= read -r link; do
 # Strip any #anchor
 target="${link%%#*}"
 # Skip empty (was pure #anchor)
 if [ -z "$target" ]; then continue; fi
 # Resolve relative to the markdown file's directory
 resolved="$file_dir/$target"
 # The assembled site serves the guide's pages and the tracked pages of
 # docs/ (the landing page, the report card) side by side at its root
 # (scripts/gen_site/site_assemble.cx), so a docs-src/ source may name a
 # page of docs/ by its bare name: a guide section linking the report
 # card, the landing page linking it (cx-private#2117).
 site_root=""
 case "$file" in
 docs-src/*|*/docs-src/*) site_root="$ROOT/docs/$target" ;;
 esac
 # A .cxd source's bare page link (`xap.html`, `repo-cx.html`) names a
 # page `make guide` RENDERS into docs/guide/ — generated and gitignored,
 # so in a fresh worktree it is not there and the link read as broken for
 # that reason alone (6 of them on the 12-05 release dry run; it passed only
 # in the release's own order, after a docs build). The site manifest
 # (docs-src/site/manifest.cxd [files]) declares every page the site
 # serves, one bare path per line, and `make site-check` holds the
 # assembled tree to it — so a page declared there is resolved without a
 # render, and a page declared nowhere still fails (cx-private#2126 item 5).
 manifest_page=""
 case "$file:$target" in
 *.cxd:*/*) ;;
 *.cxd:*.html) manifest_page="$target" ;;
 # The front page's source is a site source too: a bare page link in it
 # names a served page, declared in the same manifest (cx-private#2127).
 *docs-src/site/*.md:*/*) ;;
 *docs-src/site/*.md:*.html) manifest_page="$target" ;;
 esac
 if [ -e "$resolved" ]; then
 PASS=$((PASS + 1))
 elif [ -n "$site_root" ] && [ -e "$site_root" ]; then
 PASS=$((PASS + 1))
 elif [ -n "$manifest_page" ] && [ -f "$SITE_MANIFEST" ] && grep -qxF "$manifest_page" "$SITE_MANIFEST"; then
 PASS=$((PASS + 1))
 else
 FAIL=$((FAIL + 1))
 FAIL_DETAILS+=("$file → $target (resolved as $resolved)")
 fi
 done < <(awk 'BEGIN{fence=0} /^[[:space:]]*(```|~~~)/{fence=!fence; next} !fence' "$file" \
 | perl -0777 -pe 's/(?<!`)(`+)(?!`)(.*?)(?<!`)\1(?!`)//gs' \
 | grep -oE '\]\(([^)]+)\)' \
 | sed -E 's/^\]\(//; s/\)$//' \
 | grep -vE '^(https?:|mailto:|#)' \
 | grep -vE '^$')
done

echo "verify-doc-links: $PASS passed, $FAIL failed"
if [ $FAIL -ne 0 ]; then
 echo ""
 echo "Broken links:"
 for d in "${FAIL_DETAILS[@]}"; do echo " $d"; done
 exit 1
fi
exit 0

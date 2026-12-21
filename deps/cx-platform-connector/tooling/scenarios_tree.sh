#!/bin/sh
# tooling/scenarios_tree.sh — `make scenarios-tree`: every reference scenario
# run against THIS TREE's stdlib/connector.cx and stdlib/sync.cx, not the copy
# compiled into $CX (cx-platform-connector#87).
#
# `make scenarios` grades the scenarios with the connector the cx binary
# embeds, so a connector change is not graded there until a cx is rebuilt
# with it: connector main 74e8124 broke four reference scenarios (bulk-export,
# crm-rest, graphql-catalog, legacy-soap) and this repository's gate stayed
# green; the front door's verify-examples saw it at the next pin move.
#
# Each package is copied to a scratch directory with the two sources beside
# it (a scenario's grants cover its own package directory), and every
# [?lib 'cx-platform/connector'] / [?lib 'cx-platform/sync'] in the package,
# its scenario and the tree's sync.cx names that copy instead. Everything
# else — run.sh, expected.txt, the mocks — is the package's own, and the
# pass rule is `make scenarios`'s: the merged output equals expected.txt.
#
# Usage: CX=<cx> sh tooling/scenarios_tree.sh [<reference/connectors/NAME/scenario> ...]
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CX=${CX:?CX=<path to cx> is required}
REF=$ROOT/reference/connectors
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cx-conn-scen.XXXXXX") || exit 2
trap 'rm -rf "$TMP"' EXIT INT TERM
# the physical path: a scenario's read grant is checked against the resolved
# path (macOS /var is /private/var), so an import through a symlink is denied
TMP=$(cd "$TMP" && pwd -P) || exit 2
cp -R "$REF" "$TMP/connectors" || exit 2

# rewrite <file> <dir holding connector-tree.cx and sync-tree.cx>
rewrite() {
	perl -i -pe "
		s#\\[\\?lib 'cx-platform/connector'\\]#[?lib '\$ENV{D}/connector-tree.cx' as=connector]#g;
		s#\\[\\?lib 'cx-platform/connector' #[?lib '\$ENV{D}/connector-tree.cx' #g;
		s#\\[\\?lib 'cx-platform/sync'\\]#[?lib '\$ENV{D}/sync-tree.cx' as=sync]#g;
		s#\\[\\?lib 'cx-platform/sync' #[?lib '\$ENV{D}/sync-tree.cx' #g;
	" "$1"
}

if [ $# -gt 0 ]; then LIST="$*"; else LIST=$(cd "$ROOT" && ls -d reference/connectors/*/scenario 2>/dev/null); fi
rc=0; n=0
for s in $LIST; do
	[ -f "$ROOT/$s/run.sh" ] && [ -f "$ROOT/$s/expected.txt" ] || continue
	pkg=$(basename "$(dirname "$s")")
	D=$TMP/connectors/$pkg; export D
	cp "$ROOT/stdlib/connector.cx" "$D/connector-tree.cx"
	cp "$ROOT/stdlib/sync.cx" "$D/sync-tree.cx"
	rewrite "$D/sync-tree.cx"
	for f in "$D"/*.cx "$D"/scenario/*.cx; do [ -f "$f" ] && rewrite "$f"; done
	out=$(cd "$D/scenario" && CX="$CX" sh ./run.sh 2>&1)
	n=$((n + 1))
	if [ "$out" = "$(cat "$D/scenario/expected.txt")" ]; then echo "PASS $s (tree connector)"
	else echo "FAIL $s (tree connector)"; printf '%s\n' "$out" | diff -u "$D/scenario/expected.txt" - | sed -n '3,60p'; rc=1; fi
done
[ $rc -eq 0 ] || { echo 'scenarios-tree FAILED' >&2; exit 1; }
echo "scenarios-tree OK — $n scenario(s) against the tree's connector.cx + sync.cx"

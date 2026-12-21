#!/bin/sh
# scripts/deps_snapshot_check.sh — the pins of a SOURCE SNAPSHOT, verified with
# no cx and no fetch (https://github.com/cx-home/cx-private/issues/2131).
#
# WHAT A SNAPSHOT IS. The release publishes the front door's tree with the
# source of each pinned repository carried under deps/<repo>/ as ordinary
# tracked files, and deps/SNAPSHOT.cxd beside them:
#
#   [snapshot head=<release sha> tag=<tag>
#     [dep repo=<repo> sha=<pinned sha> tree=<the pin's git tree>]
#     [omitted repo=<repo> why='…']]
#
# In a development checkout deps/<repo>/ is a git checkout that
# scripts/deps_sync.cx fetches from the repository that owns it. In a snapshot
# there is nothing to fetch and nobody to fetch from: the reader has this one
# repository. So `make deps-sync`, `make deps-check` and
# scripts/deps_bootstrap.sh all come here when deps/SNAPSHOT.cxd exists, and
# the question changes from "is each checkout at its pin" to "does the carried
# source match the pin deps.cxd names".
#
# WHY THIS IS SHELL AND NOT CX (AGENTS.md rule 6): the same reason as
# scripts/deps_bootstrap.sh — it runs on a fresh clone before any cx exists.
#
# IT NEVER WARNS (the rule of scripts/deps_sync.cx). Every row of deps.cxd is
# one of:
#   carried   a [dep] row of the snapshot with the SAME sha, deps/<repo>/ is a
#             directory with no .git of its own, and — when this tree is a git
#             checkout — the tree git holds at HEAD:deps/<repo> is the row's
#             tree= and no tracked file under it is changed or removed (the
#             build's own outputs under deps/<repo>/ are untracked and are
#             not read).
#   omitted   an [omitted] row of the snapshot names the repository: it is not
#             a build input and the snapshot does not carry it.
# Anything else is a refusal and the exit is 1: a sha that differs
# (`snapshot-stale`), a carried directory that is not there
# (`snapshot-missing`), a directory that is a checkout (`snapshot-checkout`),
# a tree that differs (`snapshot-drift`), a pinned repository the snapshot
# does not mention (`snapshot-unnamed`).
#
# Usage:  sh scripts/deps_snapshot_check.sh [deps.cxd] [deps]
#         sh scripts/deps_snapshot_check.sh --selftest
# Exit:   0 every row carried or omitted; 1 a refusal, each named; 2 no
#         deps.cxd or no deps/SNAPSHOT.cxd to read.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

field() { # field <row> <name> — the value of name= in a [..] row, or empty
  printf '%s\n' "$1" | grep -oE "$2=[^] ]+" | head -1 | sed "s/^$2=//"
}

check() { # check <deps.cxd> <deps dir> <git toplevel or ''> — prints, returns 0/1/2
  deps_cxd="$1"; deps_dir="$2"; top="$3"
  snap="$deps_dir/SNAPSHOT.cxd"
  [ -f "$deps_cxd" ] || { echo "deps-snapshot: no $deps_cxd to read" >&2; return 2; }
  [ -f "$snap" ] || { echo "deps-snapshot: no $snap — this tree is not a source snapshot" >&2; return 2; }
  bad=0; carried=0; omitted=0
  rows="$(grep -oE '\[dep [^]]*\]' "$deps_cxd")"
  [ -n "$rows" ] || { echo "deps-snapshot: $deps_cxd has no [dep] row" >&2; return 2; }
  old_ifs="$IFS"; IFS='
'
  for row in $rows; do
    IFS="$old_ifs"
    repo="$(field "$row" repo)"; sha="$(field "$row" sha)"
    srow="$(grep -oE "\[dep repo=$repo [^]]*\]" "$snap" | head -1 || true)"
    if [ -z "$srow" ]; then
      if grep -qE "\[omitted repo=$repo[] ]" "$snap"; then omitted=$((omitted + 1)); continue; fi
      echo "deps-snapshot: REFUSED (snapshot-unnamed) $repo — deps.cxd pins it and $snap neither carries nor omits it" >&2
      bad=$((bad + 1)); continue
    fi
    ssha="$(field "$srow" sha)"; stree="$(field "$srow" tree)"
    if [ "$ssha" != "$sha" ]; then
      echo "deps-snapshot: REFUSED (snapshot-stale) $repo — deps.cxd pins $sha, the snapshot carries $ssha" >&2
      bad=$((bad + 1)); continue
    fi
    if [ ! -d "$deps_dir/$repo" ]; then
      echo "deps-snapshot: REFUSED (snapshot-missing) $repo — $snap carries it and $deps_dir/$repo is not there" >&2
      bad=$((bad + 1)); continue
    fi
    if [ -e "$deps_dir/$repo/.git" ]; then
      echo "deps-snapshot: REFUSED (snapshot-checkout) $repo — $deps_dir/$repo is a git checkout inside a snapshot; remove $snap to work from checkouts" >&2
      bad=$((bad + 1)); continue
    fi
    if [ -n "$top" ]; then
      rel="$(cd "$deps_dir/$repo" && pwd)"; rel="${rel#"$top"/}"
      have="$(git -C "$top" rev-parse -q --verify "HEAD:$rel" 2>/dev/null || echo none)"
      dirty="$(git -C "$top" status --porcelain --untracked-files=no -- "$rel" 2>/dev/null | head -1)"
      if [ "$have" != "$stree" ] || [ -n "$dirty" ]; then
        echo "deps-snapshot: REFUSED (snapshot-drift) $repo — the snapshot was cut with tree $stree; this checkout holds ${have}${dirty:+ with local changes} at $rel" >&2
        bad=$((bad + 1)); continue
      fi
    fi
    carried=$((carried + 1))
  done
  IFS="$old_ifs"
  if [ "$bad" -ne 0 ]; then
    echo "deps-snapshot: FAILED — $bad refusal(s); the carried source is not the source deps.cxd pins" >&2
    return 1
  fi
  if [ -n "$top" ]; then how="sha and tree"; else how="sha (no git checkout here: the trees are not compared)"; fi
  echo "deps-snapshot: OK — source snapshot, $carried pinned repositories carried and verified by $how, $omitted omitted, nothing fetched"
  return 0
}

selftest() {
  t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
  fails=0
  want() { # want <name> <expected rc> <expected text> <deps.cxd> <deps> <top>
    set +e; out="$(check "$4" "$5" "$6" 2>&1)"; rc=$?; set -e
    if [ "$rc" -ne "$2" ] || ! printf '%s' "$out" | grep -q "$3"; then
      echo "deps-snapshot selftest: FAIL $1 — rc $rc (want $2), wanted '$3' in: $out" >&2; fails=$((fails + 1))
    fi
  }
  a=1111111111111111111111111111111111111111; b=2222222222222222222222222222222222222222
  mkdir -p "$t/r/deps/one/src" "$t/r/deps/two"
  echo x > "$t/r/deps/one/src/f"; echo y > "$t/r/deps/two/g"
  printf '[deps\n  [dep repo=one sha=%s module=one]\n  [dep repo=two sha=%s module=two]\n  [dep repo=three sha=%s module=three]\n]\n' "$a" "$b" "$a" > "$t/r/deps.cxd"
  git -C "$t/r" init -q; git -C "$t/r" add -A
  git -C "$t/r" -c user.name=t -c user.email=t@t commit -q -m snap
  t1="$(git -C "$t/r" rev-parse HEAD:deps/one)"; t2="$(git -C "$t/r" rev-parse HEAD:deps/two)"
  snap() { printf '[snapshot head=%s tag=v0\n%s\n]\n' "$a" "$1" > "$t/r/deps/SNAPSHOT.cxd"
           git -C "$t/r" add -A; git -C "$t/r" -c user.name=t -c user.email=t@t commit -q -m s --allow-empty; }
  top="$(cd "$t/r" && pwd -P)"; d="$top/deps"
  good="  [dep repo=one sha=$a tree=$t1]
  [dep repo=two sha=$b tree=$t2]
  [omitted repo=three why='not a build input']"
  snap "$good";                                   want ok 0 '2 pinned repositories carried and verified by sha and tree, 1 omitted' "$top/deps.cxd" "$d" "$top"
  want no-git 0 'the trees are not compared' "$top/deps.cxd" "$d" ''
  snap "$(printf '%s' "$good" | sed "s/sha=$b/sha=$a/")"; want stale 1 'snapshot-stale) two' "$top/deps.cxd" "$d" "$top"
  snap "$(printf '%s' "$good" | grep -v omitted)";  want unnamed 1 'snapshot-unnamed) three' "$top/deps.cxd" "$d" "$top"
  snap "$(printf '%s' "$good" | sed "s/tree=$t2/tree=$t1/")"; want drift 1 'snapshot-drift) two' "$top/deps.cxd" "$d" "$top"
  snap "$good"; echo z >> "$top/deps/one/src/f";    want edited 1 'snapshot-drift) one' "$top/deps.cxd" "$d" "$top"
  git -C "$top" checkout -q -- deps/one; mkdir "$top/deps/two/.git"; want checkout 1 'snapshot-checkout) two' "$top/deps.cxd" "$d" "$top"
  rmdir "$top/deps/two/.git"; mv "$top/deps/two" "$top/two.away"; want missing 1 'snapshot-missing) two' "$top/deps.cxd" "$d" ''
  mv "$top/two.away" "$top/deps/two"; rm "$top/deps/SNAPSHOT.cxd"; want no-snapshot 2 'not a source snapshot' "$top/deps.cxd" "$d" "$top"
  if [ "$fails" -ne 0 ]; then echo "deps-snapshot selftest: FAILED — $fails case(s)" >&2; exit 1; fi
  echo "deps-snapshot selftest: OK — 9 cases (carried, no git, stale sha, unnamed, tree drift, edited file, checkout inside, missing, no snapshot)"
}

if [ "${1:-}" = "--selftest" ]; then selftest; exit 0; fi

DEPS_CXD="${1:-$ROOT/deps.cxd}"
DEPS_DIR="${2:-$ROOT/deps}"
TOP="$(git -C "$(dirname "$DEPS_CXD")" rev-parse --show-toplevel 2>/dev/null || true)"
check "$DEPS_CXD" "$DEPS_DIR" "$TOP"

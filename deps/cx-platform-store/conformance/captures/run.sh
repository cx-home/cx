#!/bin/sh
# conformance/captures/run.sh — tooling/cxstore/inspect.cx graded on REAL
# recorded bytes (cx-platform-store#7): client-server.{c2s,s2c} is the
# examples/cxstore/client-server exchange (XSP-AUTH attach, then put-doc,
# get-doc, list-docs and query //title) as examples/cxstore/client-server/
# record.cx captured it, one raw file per TCP direction. Its transcript must
# equal client-server.transcript byte for byte (pretty-printed by cx fmt); the
# three malformed inputs must be decode's own refusal, verbatim — an unknown
# version CXER5000, a reserved flag bit CXER5005 — and a capture cut inside a
# frame is a [remainder]. Run from the repository root: CX=<cx> sh conformance/captures/run.sh
set -u
CX="${CX:-cx}"
D=conformance/captures
T=tooling/cxstore/inspect.cx
rc=0
got="$("$CX" --allow-read "$T" "$D/client-server.c2s" "$D/client-server.s2c" | "$CX" fmt)"
if [ "$got" = "$(cat "$D/client-server.transcript")" ]; then echo "PASS inspect: the client-server capture's transcript"
else echo "FAIL inspect: the client-server capture's transcript"; printf '%s\n' "$got" | diff -u "$D/client-server.transcript" - | sed -n '3,40p'; rc=1; fi
check() { # name file code
  out="$("$CX" --allow-read "$T" "$D/$2" 2>&1)"; c=$?
  if [ $c -ne 0 ] && printf '%s' "$out" | grep -q "$3"; then echo "PASS inspect: $1 refuses $3"
  else echo "FAIL inspect: $1 — expected exit 1 and $3, got exit $c: $out"; rc=1; fi
}
check 'an unknown version' version-2.c2s 'cx-err:CXER5000'
check 'a reserved flag bit' reserved-flag.c2s 'cx-err:CXER5005'
out="$("$CX" --allow-read "$T" "$D/truncated.c2s" 2>&1)"
if printf '%s' "$out" | grep -q "\[remainder dir=c2s bytes=167\]" && printf '%s' "$out" | grep -q "frames=1"; then echo "PASS inspect: a capture cut inside a frame keeps the whole frame and a [remainder]"
else echo "FAIL inspect: the truncated capture — $out"; rc=1; fi
test $rc -eq 0 && echo "inspect OK — 4 case(s)" || echo "inspect FAILED" >&2
exit $rc

#!/usr/bin/env bash
# Eager gate (https://github.com/cx-home/cx-core-code/issues/378, REVIEW-378 R4).
# Loads EVERY module a binary lists in `cx stdlib list`, one program a module,
# twice: once with every lazy lever OFF and every def built at load
# (CX_LAZY_IMPORTS=0 CX_LAZY_CONSTS=0 CX_LAZY_COMMANDS=0 CX_LAZY_HEADS=0
# CX_LAZY_CONST_WALK=1 CX_LAZY_MODULE_DEFS=0), and once with the defaults.
# A module that loads one way and not the other, or not at all, fails the gate.
# ROSTER (REVIEW-378 R2): with the defaults, each module's const pass is traced
# (CX_START_TRACE=1). A const the lazy-const gate refuses (`const lazy refused
# <module> const <name>`) keeps that module's const pass eager; each such const
# must be on the roster below with the reason it is safe, so a new const the
# gate cannot judge pure is read by a person before it lands.
# A roster row is "<module>|<why>" exactly as the trace prints the why (every
# form: `const <name> (own=…)`, `impure const <name>`, `impure builtin <tok>`,
# `directive <tok>`, `call <tok>`, `in def <name>`); the module-level `gate …`
# answers (no consts, a writer's file, …) are no purity verdict and are skipped.
roster='
cx-platform/audit|const a--registry-index (own=true)
'
# Usage: eager_gate.sh <cx binary> [<cx binary> ...]   (cli and embed profiles)
set -u
# eager_gate_refusals <trace file>: one "<module>|<why>" line per const-pass
# refusal the trace marks, module-level `gate …` answers left out
eager_gate_refusals() {
  sed -n 's/^cx-start: const lazy refused \([^ ]*\) \(.*\) heap=[0-9].*$/\1|\2/p' "$1" | grep -v '^[^|]*|gate ' | sort -u
}
[ "${1:-}" = "--refusals" ] && { eager_gate_refusals "$2"; exit 0; }
rc=0
tmp=$(mktemp -d)
cleanup() { rm -f "$tmp/list" "$tmp/p.cx" "$tmp/off" "$tmp/on"; rmdir "$tmp"; }
trap cleanup EXIT
for bin in "$@"; do
  n=0; bad=0
  "$bin" stdlib list > "$tmp/list" 2>&1 || { echo "eager_gate[$bin] FAILED: stdlib list"; rc=1; continue; }
  while IFS=$'\t' read -r name origin rest; do
    [ -z "$name" ] && continue
    case "$rest" in *"not in this build"*) continue ;; esac
    n=$((n + 1))
    printf "[?lib '%s' as=m]\n" "$name" > "$tmp/p.cx"
    env CX_LAZY_IMPORTS=0 CX_LAZY_CONSTS=0 CX_LAZY_COMMANDS=0 CX_LAZY_HEADS=0 \
        CX_LAZY_CONST_WALK=1 CX_LAZY_MODULE_DEFS=0 \
        "$bin" --allow-all "$tmp/p.cx" > "$tmp/off" 2>&1; roff=$?
    CX_START_TRACE=1 "$bin" --allow-all "$tmp/p.cx" > "$tmp/on" 2>&1; ron=$?
    while IFS= read -r row; do
      case "$roster" in *"
$row
"*) ;; *)
        bad=$((bad + 1))
        echo "eager_gate[$bin] $name: the lazy-const gate refuses \`$row\` and it is not on the roster" ;;
      esac
    done < <(eager_gate_refusals "$tmp/on")
    if [ $roff -ne 0 ] || [ $ron -ne 0 ]; then
      bad=$((bad + 1))
      echo "eager_gate[$bin] $name ($origin): levers-off exit $roff, default exit $ron"
      head -5 "$tmp/off" | sed 's/^/  off: /'
      grep -v '^cx-start:' "$tmp/on" | head -5 | sed 's/^/  on:  /'
    fi
  done < "$tmp/list"
  if [ $bad -ne 0 ]; then
    echo "eager_gate[$bin] FAILED — $bad of $n modules"; rc=1
  else
    echo "eager_gate[$bin] OK — $n modules load with every lever off and with the defaults; every gate-refused const is on the roster"
  fi
done
exit $rc

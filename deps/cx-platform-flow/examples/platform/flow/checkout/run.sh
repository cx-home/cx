#!/bin/sh
# The three port-free, journal-free commands of the local flow profile
# (`platform/flow.md` §4.15), in the order a reader meets them.
#
# $CX is the binary the grader measured; a reader outside the grader runs
# `CX=cx sh run.sh`, or types the three command lines directly.
#
# --actor is passed EXPLICITLY and that is load-bearing: the run id is the
# content address over (the document, the actor, the [args …] record), so
# the default `principal:<the OS user>` would make the id — and therefore
# this transcript — differ per machine. Pinning the actor is what makes the
# derived id an assertion instead of noise.
# --allow-read=. is the env program's own read: `checkout.env.cx` imports the
# acts with `[?lib './orders.cx']`, a PATH-FORM module read off disk, and that
# charges `read` judged by the granted roots (#1539, RULED: 1061-a (5)). The
# root is the scenario directory and nothing wider. `flow diagram` needs no
# grant — it never opens --env.
set -u
CX="${CX:-cx}"

echo '$ cx flow validate checkout.flow.cx --env checkout.env.cx --allow-read=.'
"$CX" flow validate checkout.flow.cx --env checkout.env.cx --allow-read=.
echo "exit=$?"

echo
echo '$ cx flow diagram checkout.flow.cx --level=min'
"$CX" flow diagram checkout.flow.cx --level=min
echo "exit=$?"

echo
echo '$ cx flow run checkout.flow.cx --env checkout.env.cx --ephemeral --actor=principal:example --sku=SKU-88 --qty=3 --unit=9.50 --allow-read=.'
"$CX" flow run checkout.flow.cx --env checkout.env.cx --ephemeral \
      --actor=principal:example --sku=SKU-88 --qty=3 --unit=9.50 --allow-read=.
echo "exit=$?"

# The refusal, on the SAME document. An act's [err …] is a VALUE: it lands
# in the step's own [result …], the run's status says what happened to the
# whole thing, and the CLI's exit code is 1. Nothing is thrown and nothing
# is hidden — and because `check` is the pivot with nothing before it, a
# failure at the irreversible point leaves the run :compensated with no
# compensation to run.
echo
echo '$ cx flow run checkout.flow.cx --env checkout.env.cx --ephemeral --actor=principal:example --sku=SKU-88 --qty=0 --unit=9.50 --allow-read=.'
"$CX" flow run checkout.flow.cx --env checkout.env.cx --ephemeral \
      --actor=principal:example --sku=SKU-88 --qty=0 --unit=9.50 --allow-read=.
echo "exit=$?"

# A value that fails the document's own [args …] declaration never reaches
# an act at all: the CLI refuses it and names the flag.
echo
echo '$ cx flow run checkout.flow.cx --env checkout.env.cx --ephemeral --actor=principal:example --sku=SKU-88 --qty=three --unit=9.50 --allow-read=.'
"$CX" flow run checkout.flow.cx --env checkout.env.cx --ephemeral \
      --actor=principal:example --sku=SKU-88 --qty=three --unit=9.50 --allow-read=.
echo "exit=$?"

echo
echo '$ ls -d .cx 2>/dev/null || echo "no .cx/ — --ephemeral persists nothing"'
ls -d .cx 2>/dev/null || echo "no .cx/ — --ephemeral persists nothing"

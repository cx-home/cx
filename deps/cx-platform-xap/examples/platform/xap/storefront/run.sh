#!/bin/sh
# A XAP instance, from scaffold to two green gates.
#
# Every file beside this one was written by `cx xap init storefront`, byte
# for byte, and nothing was fixed up afterwards. That is the claim this
# scenario exists to hold: the scaffold COMPOSES AS GENERATED. If a change
# to the composer, the grammar join or the surface derivation breaks that,
# this transcript moves and the grader says so.
#
# `--allow-read` is for reading the sibling feature packages off disk; the
# composition itself reaches nothing.
set -u
CX="${CX:-cx}"

echo '$ cx --allow-read compose.cx'
"$CX" --allow-read compose.cx; rc=$?
echo
echo "exit=$rc"

echo
echo '$ cx xap check-surface .'
"$CX" xap check-surface .; rc=$?
echo "exit=$rc"

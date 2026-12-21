#!/bin/sh
# Attribute projection: what a response is allowed to carry.
#
# No grant at all — every scim verb is pure, and both programs carry their
# payloads as literals.
set -u
CX="${CX:-cx}"

echo '$ cx project.cx'
"$CX" project.cx; rc=$?
echo
echo "exit=$rc"

echo
echo '$ cx no-leak.cx'
"$CX" no-leak.cx; rc=$?
echo
echo "exit=$rc"

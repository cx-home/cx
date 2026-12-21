#!/bin/sh
# A SAML 2.0 assertion becomes a tenant-scoped session, and the four
# tamperings the same service provider refuses.
#
# --allow-read is for the identity provider's two files on disk. Every saml
# verb is pure, `now` is an argument, and nothing here reaches a socket.
set -u
CX="${CX:-cx}"

echo '$ cx --allow-read session.cx'
"$CX" --allow-read session.cx; rc=$?
echo
echo "exit=$rc"

echo
echo '$ cx --allow-read tampering.cx'
"$CX" --allow-read tampering.cx; rc=$?
echo
echo "exit=$rc"

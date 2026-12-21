#!/bin/sh
# An OpenID Connect authorization-code + PKCE login, and the five wrong
# tokens the same relying party refuses.
#
# No capability granted, and none needed: the mock identity provider is
# documents plus minting, and every verb on the accepting side is pure.
# `now` is an argument, so these two transcripts do not age.
# --allow-read=.. because both programs import the mock identity provider with
# `[?lib '../mock-idp/idp.cx']` — a path-form module read off disk, which charges
# `read` judged by the granted roots (#1539, RULED: 1061-a (5)). The root is the
# sso example directory, the narrowest that covers the sibling. The third
# command's bare `--allow-read` is left exactly as it was: its point is that the
# answer does not change, and it still does not.
set -u
CX="${CX:-cx}"

echo '$ cx --allow-read=.. login.cx'
"$CX" --allow-read=.. login.cx; rc=$?
echo
echo "exit=$rc"

echo
echo '$ cx --allow-read=.. refusals.cx'
"$CX" --allow-read=.. refusals.cx; rc=$?
echo
echo "exit=$rc"

# The relying party never dials anything here, so a run with no net grant at
# all is the same run. Proving that is the point: the accepting half of a
# login is offline by construction, and this line is what says so.
echo
echo '$ cx --allow-read login.cx   # the same answer: nothing here reaches a socket'
"$CX" --allow-read login.cx; rc=$?
echo
echo "exit=$rc"

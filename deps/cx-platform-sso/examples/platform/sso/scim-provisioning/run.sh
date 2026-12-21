#!/bin/sh
# SCIM provisioning as the SSO deployment sees it: create, patch,
# echo (projected), deprovision, page.
#
# The two booleans in the middle of the output are the whole point:
# `patched-map-holds-password` is true and `response-echo-holds-password`
# is false. The hazard and the fix, in one transcript.
set -u
CX="${CX:-cx}"

echo '$ cx provision.cx'
"$CX" provision.cx; rc=$?
echo
echo "exit=$rc"

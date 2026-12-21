#!/bin/sh
# SCIM provisioning, as a service provider sees it. Every scim verb is pure;
# --allow-read is for the two request payloads on disk, nothing else.
#
# Each status is captured into `rc` BEFORE anything else is echoed — the
# trailing `echo` that supplies the missing newline would otherwise be the
# command whose status `$?` reports, and every refusal below would read as a
# success.
set -u
CX="${CX:-cx}"

echo '$ cx --allow-read provision.cx'
"$CX" --allow-read provision.cx; rc=$?
echo
echo "exit=$rc"

echo
echo '$ cx --allow-read filter.cx'
"$CX" --allow-read filter.cx; rc=$?
echo
echo "exit=$rc"

# Deny-by-default is not decorative: without the grant the program refuses
# at its own effect point and names the flag that would allow it.
echo
echo '$ cx provision.cx'
"$CX" provision.cx; rc=$?
echo
echo "exit=$rc"

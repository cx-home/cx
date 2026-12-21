#!/usr/bin/env bash
# tools/mail_interop_real.sh PROVIDER — the mail interop rows against a REAL
# provider account (cx-platform-mail#1; RULED: 1085-a, 1085-e addendum).
#
# OUR client (cx-platform/imap + cx-platform/smtp), the provider's servers,
# OAuth 2 bearer auth. The matrix in the front door's Operations guide
# (docs-src/canonical/sections/17-operations.cxd, child ops-mail-compat) has
# a row per provider that reads NOT YET VERIFIED until this has been run
# against it and the verdict recorded; tools/mail_matrix_check.sh fails the
# release while any row still does.
#
# THE TOKEN. Real providers take OAUTHBEARER (RFC 7628) or XOAUTH2 — no
# password. An agent with no browser holds a per-user ACCESS token through
# the OAuth device-code grant (RFC 8628), which cx-stdlib/oidc carries
# (oidc.md §3.2): the operator runs the grant once, approves it at the
# provider, and exports the access token here. This script reads it from the
# environment, hands it to the driver through the environment, and never
# writes or prints it.
#
# THE ROWS (tools/mail_drive.cx): connect (greeting, CAPABILITY, AUTHENTICATE,
# ENABLE), list, select INBOX, sync (a baseline sync-state), noop, submit (one
# message to the account's own address), logout. The verdict is PASS only
# when every row passed; a row the driver could not reach is SKIPPED, which
# is a FAIL here — the matrix must never claim more than was driven.
#
# Usage:
#   tools/mail_interop_real.sh gmail
#   tools/mail_interop_real.sh m365
#   tools/mail_interop_real.sh fastmail
#
# Environment, with PROVIDER upper-cased (gmail -> GMAIL):
#   CX_MAIL_<PROVIDER>_USER    the account address (also the SASL authcid)
#   CX_MAIL_<PROVIDER>_TOKEN   an OAuth 2 access token for it
#   CX_MAIL_<PROVIDER>_IMAP    host:port   (default: the provider's imaps:993)
#   CX_MAIL_<PROVIDER>_SMTP    host:port   (default: the provider's submission)
#   CX_MAIL_<PROVIDER>_MECH    oauthbearer | xoauth2   (default per provider)
#   CX_BIN                     the cx to drive (default: cx on PATH)
set -uo pipefail
cd "$(dirname "$0")/.."

PROVIDER="${1:-}"
case "$PROVIDER" in
  gmail)    D_IMAP=imap.gmail.com:993;        D_SMTP=smtp.gmail.com:465;      D_MECH=xoauth2 ;;
  m365)     D_IMAP=outlook.office365.com:993; D_SMTP=smtp.office365.com:587;  D_MECH=xoauth2 ;;
  fastmail) D_IMAP=imap.fastmail.com:993;     D_SMTP=smtp.fastmail.com:465;   D_MECH=oauthbearer ;;
  "")
    echo "usage: tools/mail_interop_real.sh PROVIDER   (gmail | m365 | fastmail)" >&2
    exit 2 ;;
  *) D_IMAP=""; D_SMTP=""; D_MECH=oauthbearer ;;
esac

UP="$(printf '%s' "$PROVIDER" | tr '[:lower:]-' '[:upper:]_')"
eval "USER_=\${CX_MAIL_${UP}_USER:-}"
eval "TOKEN_=\${CX_MAIL_${UP}_TOKEN:-}"
eval "IMAP_=\${CX_MAIL_${UP}_IMAP:-$D_IMAP}"
eval "SMTP_=\${CX_MAIL_${UP}_SMTP:-$D_SMTP}"
eval "MECH_=\${CX_MAIL_${UP}_MECH:-$D_MECH}"
CX="${CX_BIN:-cx}"

missing=""
[ -n "$USER_" ]  || missing="$missing CX_MAIL_${UP}_USER"
[ -n "$TOKEN_" ] || missing="$missing CX_MAIL_${UP}_TOKEN"
[ -n "$IMAP_" ]  || missing="$missing CX_MAIL_${UP}_IMAP"
[ -n "$SMTP_" ]  || missing="$missing CX_MAIL_${UP}_SMTP"
if [ -n "$missing" ]; then
  echo "mail-interop-real($PROVIDER): no account configured — unset:$missing" >&2
  echo "  obtain an access token with the oidc device grant (oidc.md §3.2), export it and re-run." >&2
  echo "  This is a REFUSAL, not a pass: the matrix row for $PROVIDER stays NOT YET VERIFIED." >&2
  exit 2
fi

IMAP_HOST="${IMAP_%%:*}"; SMTP_HOST="${SMTP_%%:*}"
OUT="$(CX_MAIL_USER="$USER_" CX_MAIL_TOKEN="$TOKEN_" CX_MAIL_IMAP="$IMAP_" CX_MAIL_SMTP="$SMTP_" CX_MAIL_MECH="$MECH_" \
  "$CX" --allow-net="$IMAP_HOST,$SMTP_HOST" --allow-env tools/mail_drive.cx 2>&1)"
RC=$?
printf '%s\n' "$OUT" | grep '^\[row ' || true

rows=$(printf '%s\n' "$OUT" | grep -c '^\[row ' || true)
passed=$(printf '%s\n' "$OUT" | grep -c '^\[row .*verdict=:pass' || true)
if [ "$RC" -ne 0 ] || [ "$rows" -ne 6 ]; then
  echo "mail-interop-real($PROVIDER): the driver did not report its six rows (exit $RC):" >&2
  printf '%s\n' "$OUT" | grep -v '^\[row ' >&2
  exit 1
fi
STAMP="$(date -u +%Y-%m-%d)"
if [ "$passed" -eq 6 ]; then
  echo "mail-interop-real($PROVIDER): VERIFIED — 6/6 rows ($MECH_; connect list select sync noop submit) $STAMP"
  echo "  record it in the ops-mail-compat row: verdict VERIFIED, how 'tools/mail_interop_real.sh $PROVIDER', at $STAMP"
  exit 0
fi
echo "mail-interop-real($PROVIDER): FAILED — $passed/6 rows passed $STAMP" >&2
exit 1

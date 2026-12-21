#!/bin/sh
# `cx flow simulate` — the document's behaviour, driven by a table of
# answers instead of by acts (`platform/flow.md` §4.15). Journal-free,
# capability-free, and it invokes nothing.
# --allow-read=.. because `simulate.env.cx` imports the acts with
# `[?lib '../checkout/orders.cx']` — a path-form module read off disk, which
# charges `read` judged by the granted roots (#1539, RULED: 1061-a (5)). The
# root is the flow example directory, the narrowest that covers the sibling.
# The THIRD command deliberately passes no --env and needs no grant: that is
# the point it makes.
set -u
CX="${CX:-cx}"

echo '$ cx flow simulate ../checkout/checkout.flow.cx results.cx --env simulate.env.cx --sku=SKU-88 --qty=3 --unit=9.50 --allow-read=..'
"$CX" flow simulate ../checkout/checkout.flow.cx results.cx --env simulate.env.cx \
      --sku=SKU-88 --qty=3 --unit=9.50 --allow-read=..
echo "exit=$?"

echo
echo '$ cx flow simulate ../checkout/checkout.flow.cx results-refused.cx --env simulate.env.cx --sku=SKU-88 --qty=0 --unit=9.50 --allow-read=..'
"$CX" flow simulate ../checkout/checkout.flow.cx results-refused.cx --env simulate.env.cx \
      --sku=SKU-88 --qty=0 --unit=9.50 --allow-read=..
echo "exit=$?"

# A simulation still RESOLVES. Drop the --env and the document names acts
# the executing environment cannot produce, which is a refusal and not a
# pretend run.
echo
echo '$ cx flow simulate ../checkout/checkout.flow.cx results.cx --sku=SKU-88 --qty=3 --unit=9.50'
"$CX" flow simulate ../checkout/checkout.flow.cx results.cx \
      --sku=SKU-88 --qty=3 --unit=9.50
echo "exit=$?"

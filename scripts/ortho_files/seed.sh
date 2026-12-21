#!/bin/sh
# scripts/ortho_files/seed.sh <dir> — the one tree every address form of `make test-ortho-files` starts from
# (the servers' trees inside the container and the local column's tree on the client alike).
d=$1
mkdir -p $d/in $d/out $d/log $d/tmp $d/archive/sub $d/secret
printf 'id,qty\n1,2\n' > $d/in/orders-1.csv
printf 'id,qty\n3,4\n' > $d/in/orders-2.csv
printf '[users [user name=Alice role=admin] [user name=Bob role=dev]]\n' > $d/in/users.cx
printf '\000\001\002\377\376\r\n\200x' > $d/in/blob.bin
printf 'one\n' > $d/log/a.log; printf 'bye\n' > $d/tmp/gone.txt; printf 'from\n' > $d/tmp/from.txt
printf 'over\n' > $d/tmp/over.txt; printf 'old\n' > $d/archive/old.csv; printf 'k\n' > $d/secret/keys.txt

#!/bin/bash
# the best this machine does: every Embench program with three compiler targets, three times each; prints "name cycles" (smallest median)
cd $(dirname $0); T=$(mktemp -d)
for m in ${TARGETS:-native x86-64-v3 graniterapids}; do sed "s/-march=native/-march=$m/" run.sh > run_$m.tmp.sh; chmod +x run_$m.tmp.sh; for i in 1 2 3; do ./run_$m.tmp.sh > $T/$m.$i 2>/dev/null; done; rm run_$m.tmp.sh; done
awk '$NF == 1 && $1 != "" { for (i = 1; i < NF; i++) if ($i == "median") v = $(i + 1); if (!($1 in b) || v < b[$1]) b[$1] = v } END { for (k in b) print k, b[k] }' $T/* | sort; rm -r $T

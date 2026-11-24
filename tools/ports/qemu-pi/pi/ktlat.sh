#!/bin/sh
# ktrace a running QEMU for N seconds; per-address umtx_sleep durations and
# ppoll durations (to see lock handoff stalls).   ktlat.sh [secs]
Q=$(pgrep qemu-system); [ -n "$Q" ] || { echo "no qemu"; exit 1; }
ktrace -f /tmp/q.kt -t c -p $Q; sleep ${1:-2}; ktrace -C
kdump -T -f /tmp/q.kt | awk '
$4=="CALL" && $5 ~ /^umtx_sleep/ { split($5,a,"[(,]"); addr[$1]=a[2]; t0[$1]=$3; next }
$4=="RET" && $5=="umtx_sleep" && ($1 in t0) { d=($3-t0[$1])*1e6; k=addr[$1]; n[k]++; s[k]+=d; if (d>9000) big[k]++; if (d>m[k]) m[k]=d; delete t0[$1]; next }
$4=="CALL" && $5 ~ /^ppoll/ { p0[$1]=$3; next }
$4=="RET" && $5=="ppoll" && ($1 in p0) { d=($3-p0[$1])*1e6; pn++; ps+=d; delete p0[$1] }
END { for (k in n) printf "umtx %s: n=%d avg=%.0fus max=%.0fus >9ms=%d\n", k, n[k], s[k]/n[k], m[k], big[k]; printf "ppoll n=%d avg=%.0fus\n", pn, (pn?ps/pn:0) }' | sort -t= -k2 -rn | head
rm -f /tmp/q.kt

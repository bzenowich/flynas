#!/bin/sh
# pct.sh NAME SECS: snapshot kern.pctrack (sys + intr buffers, all cpus) every 0.3 s for SECS
o=/root/hwb/pct.$1; : > $o
end=$(( $(date +%s) + $2 ))
while [ $(date +%s) -lt $end ]; do pctrack -n >> $o; sleep 0.3; done
grep -cE '^\s+0x' $o

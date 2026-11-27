#!/bin/sh
# Disk phases on the s9 scratch slices only (never s1/s2/s5).
# E6: all four at once, 1M writes, 2 GB each.
sh /root/hwb/snap.sh
P=""; for d in da0 da1 da2 da3; do (dd if=/dev/zero of=/dev/${d}s9 bs=1m count=2048 2>&1 | awk -v d=$d '/transferred/ { printf "E6 %s 1M write: %6.1f MB/s\n", d, $1 / $5 / 1e6 }') & P="$P $!"; done
wait $P
sh /root/hwb/snap.sh
# E6r: all four at once, 1M reads, 2 GB each.
P=""; for d in da0 da1 da2 da3; do (dd if=/dev/${d}s9 of=/dev/null bs=1m count=2048 2>&1 | awk -v d=$d '/transferred/ { printf "E6r %s 1M read: %6.1f MB/s\n", d, $1 / $5 / 1e6 }') & P="$P $!"; done
wait $P
sh /root/hwb/snap.sh
# E7-ish: 16 parallel 4K / 8K readers on one EVO (da1s9) and one BX500 (da0s9)
for d in da1 da0; do for bs in 4 8; do
  t0=$(date +%s.%N 2>/dev/null || date +%s)
  s=$(date +%s)
  P=""; i=0; while [ $i -lt 16 ]; do dd if=/dev/${d}s9 of=/dev/null bs=${bs}k count=4000 skip=$((i * 100000 + 7)) 2>/dev/null & P="$P $!"; i=$((i+1)); done
  wait $P
  e=$(date +%s)
  echo "E7 $d ${bs}K x16 readers: 64000 ios in $((e - s)) s = $((64000 / (e - s > 0 ? e - s : 1))) IOPS"
done; done
sysctl dev.uas | grep resets
sh /root/hwb/snap.sh

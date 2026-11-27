#!/bin/sh
# E7: 16 parallel 4K/8K readers (QD up to 16) on one EVO (da1s9) and one BX500 (da0s9); s9 only.
# Also all 4 disks at once with 8 readers each (4K).
sh /root/hwb/snap.sh
for d in da1 da0; do for bs in 4 8; do
  s=$(date +%s)
  P=""; i=0; while [ $i -lt 16 ]; do dd if=/dev/${d}s9 of=/dev/null bs=${bs}k count=16000 skip=$((i * 100000 + 7)) 2>/dev/null & P="$P $!"; i=$((i+1)); done
  wait $P
  e=$(date +%s)
  echo "E7 $d ${bs}K x16 readers: 256000 ios in $((e - s)) s = $((256000 / (e - s))) IOPS"
done; done
sh /root/hwb/snap.sh
s=$(date +%s)
P=""; for d in da0 da1 da2 da3; do i=0; while [ $i -lt 8 ]; do dd if=/dev/${d}s9 of=/dev/null bs=4k count=16000 skip=$((i * 200000 + 3)) 2>/dev/null & P="$P $!"; i=$((i+1)); done; done
wait $P
e=$(date +%s)
echo "E7all 4 disks x 8 readers 4K: 512000 ios in $((e - s)) s = $((512000 / (e - s))) IOPS"
sysctl dev.uas | grep resets | tr '\n' ' '; echo
sh /root/hwb/snap.sh

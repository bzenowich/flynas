#!/bin/sh
# ab.sh N: set CAM openings to N on all 4 uas disks, run the 4-disk 4K and 1M-read phases (s9 only)
for d in da0 da1 da2 da3; do camcontrol tags $d -N $1 >/dev/null; done
camcontrol tags da0 -v | grep dev_openings
sh /root/hwb/snap.sh
s=$(date +%s)
P=""; for d in da0 da1 da2 da3; do i=0; while [ $i -lt 8 ]; do dd if=/dev/${d}s9 of=/dev/null bs=4k count=16000 skip=$((i * 200000 + 3)) 2>/dev/null & P="$P $!"; i=$((i+1)); done; done
wait $P
e=$(date +%s)
echo "E7all N=$1 4 disks x 8 readers 4K: $((512000 / (e - s))) IOPS ($((e - s)) s)"
sh /root/hwb/snap.sh
P=""; for d in da0 da1 da2 da3; do (dd if=/dev/${d}s9 of=/dev/null bs=1m count=2048 2>&1 | awk -v d=$d '/transferred/ { printf "E6r %s 1M read: %6.1f MB/s\n", d, $1 / $5 / 1e6 }') & P="$P $!"; done
wait $P
sh /root/hwb/snap.sh

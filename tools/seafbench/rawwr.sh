#!/bin/sh
# Raw write tests on the s9 scratch slices only (never s1/s2/s5).
echo "## each disk alone, 1M x 4096 (4 GB) and 64K x 16384 (1 GB)"
for d in da0 da1 da2 da3; do
  dd if=/dev/zero bs=1m count=4096 2>/dev/null | dd of=/dev/${d}s9 bs=1m obs=1m 2>&1 | awk -v d=$d '/transferred/ { printf "%s 1M:  %6.1f MB/s\n", d, $1 / $5 / 1e6 }'
  dd if=/dev/zero bs=64k count=16384 2>/dev/null | dd of=/dev/${d}s9 bs=64k 2>&1 | awk -v d=$d '/transferred/ { printf "%s 64K: %6.1f MB/s\n", d, $1 / $5 / 1e6 }'
done
echo "## all four at once, 1M x 4096"
P=""; for d in da0 da1 da2 da3; do (dd if=/dev/zero bs=1m count=4096 2>/dev/null | dd of=/dev/${d}s9 bs=1m 2>&1 | awk -v d=$d '/transferred/ { printf "%s 1M parallel: %6.1f MB/s\n", d, $1 / $5 / 1e6 }') & P="$P $!"; done
wait $P
echo "## all four at once, 64K x 16384"
P=""; for d in da0 da1 da2 da3; do (dd if=/dev/zero bs=64k count=16384 2>/dev/null | dd of=/dev/${d}s9 bs=64k 2>&1 | awk -v d=$d '/transferred/ { printf "%s 64K parallel: %6.1f MB/s\n", d, $1 / $5 / 1e6 }') & P="$P $!"; done
wait $P

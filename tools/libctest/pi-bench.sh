#!/bin/sh
# run under the Pi lock (taken by the caller)
cd /root/libctest
[ "$(cat /root/PI-LOCK/owner 2>/dev/null)" = hwperf-libc ] || { echo "no lock"; exit 1; }
{ date; sysctl hw.ncpu; uptime; } > bench-env.out
sysctl -a 2>/dev/null | grep -iE 'cpu.*freq|freq.*cpu|clock' | head >> bench-env.out
./strbench-stock > bench-stock.out 2>&1
./strbench-new > bench-new.out 2>&1
./strbench-or > bench-or.out 2>&1
uptime >> bench-env.out

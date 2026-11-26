#!/bin/sh
# netsample.sh SECS: Pi-side counters over SECS seconds while a network
# test runs: genet0 interrupts/s, CPU busy % (all 4 cores), UDP counters,
# nvmm exits/s, and the busiest QEMU threads at the end.
S=$1
irq() { vmstat -i | awk '/genet0/{print $2}'; }
udp() { netstat -s -p udp | awk '/datagrams received/{r=$1} /full socket buffers/{f=$1} END{print r+0, f+0}'; }
g0=$(irq); set -- $(sysctl -n kern.cp_time); c0="$*"; u0=$(udp)
sysctl debug.nvmm_exits | sort > /tmp/nx0
sleep $S
g1=$(irq); set -- $(sysctl -n kern.cp_time); c1="$*"; u1=$(udp)
sysctl debug.nvmm_exits | sort > /tmp/nx1
echo "$c0 $c1" | awk -v s=$S '{t0=$1+$2+$3+$4+$5; t1=$6+$7+$8+$9+$10;
  printf "cpu busy %.0f%% (sys %.0f%% intr %.0f%%)\n", 100-100*($10-$5)/(t1-t0), 100*($8-$3)/(t1-t0), 100*($9-$4)/(t1-t0)}'
echo "genet0 irq/s $(( (g1 - g0) / S ))"
echo "$u0 $u1" | awk -v s=$S '{printf "udp rcvd/s %d, dropped (sockbuf full)/s %d\n", ($3-$1)/s, ($4-$2)/s}'
join /tmp/nx0 /tmp/nx1 2>/dev/null | awk -F'[: ]+' -v s=$S '$3-$2>0{printf "  %s/s %d\n", $1, ($3-$2)/s}' | sed 's/debug.nvmm_exits.//'
ps -axH -o pid,%cpu,comm,wchan 2>/dev/null | awk '/qemu/ && $2>1' | sort -k2 -rn | head -6

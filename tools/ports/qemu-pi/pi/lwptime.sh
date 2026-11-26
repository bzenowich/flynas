#!/bin/sh
# lwptime.sh SECS: CPU seconds used per QEMU thread over SECS (ps lwp times).

snap() { ps -axH -o tid=,time=,comm= | awk '/qemu/{split($2,a,"[:.]"); print $1, a[1]*60+a[2]+a[3]/100}' | sort; }
snap > /tmp/lw0; sleep $1; snap > /tmp/lw1
join /tmp/lw0 /tmp/lw1 | awk -v s=$1 '{d=$3-$2; if(d>0.05) printf "  lwp %s %.0f%%\n", $1, 100*d/s}' | sort -k3 -rn

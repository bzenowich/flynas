#!/bin/sh
# On the Pi: pi-collect.sh start VMNAME | stop
# start: hammer2 counters + df, then pimon (5 s) and QEMU %CPU/RSS (5 s)
# into /root/seafbench; stop: kill them and take the counters again.
D=/root/seafbench
case $1 in
start)
	mkdir -p $D; cd $D; rm -f *.csv *.txt *.pid
	sysctl vfs.hammer2 > h2-before.txt; df -m /data/r6pi /vm > df-before.txt
	nohup /root/seafbench-pimon 5 genet0 da0 da1 da2 da3 > pimon.csv 2>/dev/null < /dev/null &
	echo $! > pimon.pid
	nohup sh /root/seafbench-collect.sh qemu "$2" > qemu.csv 2>/dev/null < /dev/null &
	echo $! > qemu.pid
	;;
qemu)
	# Process %cpu and total time are unreliable for an nvmm QEMU (huge
	# %cpu, time going backwards), so add up the per-thread times instead.
	# qemu_cpu_pct: percent of one core (400 = all four).
	echo time,qemu_cpu_pct,qemu_rss_mb
	o=""; ot=""
	while :; do
		p=$(cat /var/run/flynas/vm-$2.pid 2>/dev/null)
		t=$(date +%s)
		c=$(ps -axH -o time= -p "$p" 2>/dev/null | awk -F'[:.]' '{ s += $1 * 60 + $2 + $3 / 100 } END { printf "%.2f", s }')
		r=$(ps -o rss= -p "$p" 2>/dev/null | awk '{ v = $1; if (v ~ /G$/) v *= 1024; else if (v ~ /M$/) v += 0; else v /= 1024; printf "%d", v }')
		[ -n "$o" ] && echo "$t,$(echo "$c $o $t $ot" | awk '{ printf "%.0f", 100 * ($1 - $2) / ($3 - $4) }'),$r"
		o=$c; ot=$t
		sleep 5
	done
	;;
stop)
	cd $D
	kill $(cat pimon.pid) $(cat qemu.pid) 2>/dev/null
	sysctl vfs.hammer2 > h2-after.txt; df -m /data/r6pi /vm > df-after.txt
	;;
esac

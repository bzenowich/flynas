#!/bin/sh
# On the Pi: lsprof.sh SECS COMM[,COMM...] — CPU over SECS of all processes
# named COMM (per-process TIME summed: user+sys, all threads), of any QEMU
# (the background seafpi VM), and the system-wide split from kern.cp_time.
# (host-prof.sh keys threads on ucomm and loses Go and Nim threads, whose
# ps -H lines carry an extra thread-name column.)
S=$1; CL=$(echo "$2" | tr , ' ')
snap() { ps -ax -o ucomm,time | awk -v cl="$CL" 'BEGIN { n = split(cl, w, " "); for (i = 1; i <= n; i++) want[w[i]] = 1 }
	{ k = $1 ~ /^qemu/ ? "other-qemu" : $1; if (!(k in want) && k != "other-qemu") next
	  n = split($2, t, ":"); s = 0; for (i = 1; i <= n; i++) s = s * 60 + t[i]; c[k] += s }
	END { for (k in want) printf "%s %.2f\n", k, c[k]; printf "other-qemu %.2f\n", c["other-qemu"] }'; }
snap > /tmp/lsprof0; c0=$(sysctl -n kern.cp_time); sleep $S; c1=$(sysctl -n kern.cp_time); snap > /tmp/lsprof1
awk -v s=$S 'NR == FNR { a[$1] = $2; next } { printf "== %s: %.1f%% of one CPU (%.2f s over %d s)\n", $1, 100 * ($2 - a[$1]) / s, $2 - a[$1], s }' /tmp/lsprof0 /tmp/lsprof1
echo "$c0 $c1" | awk '{ t = 0; for (i = 1; i <= 5; i++) { d[i] = $(i + 5) - $i; t += d[i] }
	printf "== system: busy %.1f%% of 400 (user %.1f%% sys %.1f%% intr %.1f%% idle %.1f%%)\n",
	    400 * (t - d[5]) / t, 100 * (d[1] + d[2]) / t, 100 * d[3] / t, 100 * d[4] / t, 100 * d[5] / t }'

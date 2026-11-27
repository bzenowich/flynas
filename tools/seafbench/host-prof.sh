#!/bin/sh
# On the DragonFly host (Pi), as root: host-prof.sh SECS
# Host CPU over SECS by thread name (kernel threads share pid/tid -1, so
# same-named threads are summed before the difference; idle_N is each
# CPU's idle time). QEMU's threads are listed one by one: under nvmm its
# ps %cpu is bogus, per-thread TIME is not.
S=${1:-60}
snap() { ps -axH -o pid,tid,ucomm,time | awk 'NR > 1 {
	n = split($4, t, ":"); s = 0; for (i = 1; i <= n; i++) s = s * 60 + t[i]
	k = $3; if (k ~ /^qemu/) k = k "[" $2 "]"; if (k ~ /^idle_/) k = "idle"
	c[k] += s } END { for (k in c) print k, c[k] }'; }
cp() { sysctl -n kern.cp_time; }
c0=$(cp); snap > /tmp/hp0; sleep $S; snap > /tmp/hp1; c1=$(cp)
echo "$c0 $c1" | awk '{ t = 0; for (i = 1; i <= 5; i++) { d[i] = $(i + 5) - $i; t += d[i] }
	printf "== host CPU split (kern.cp_time): user %.1f%%  sys %.1f%%  intr %.1f%%  idle %.1f%%\n",
	    100 * (d[1] + d[2]) / t, 100 * d[3] / t, 100 * d[4] / t, 100 * d[5] / t }'
echo "== threads over ${S}s, % of one CPU (400 = all 4); interrupt time is not in them"
awk -v s=$S 'NR == FNR { t[$1] = $2; next }
	{ if (!($1 in t)) next; d = $2 - t[$1]; if (d <= 0) next
	  c[$1] = d; if ($1 != "idle") busy += d }
	END {
	      printf "%7.1f  busy total\n", 100 * busy / s
	      for (k in c) if (100 * c[k] / s >= 0.5) printf "%7.1f  %s\n", 100 * c[k] / s, k }' /tmp/hp0 /tmp/hp1 | sort -rn | head -30

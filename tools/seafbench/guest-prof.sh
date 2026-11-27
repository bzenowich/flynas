#!/bin/sh
# In a Linux app guest (as root): guest-prof.sh SECS
# Per-process CPU seconds and bytes written to storage over SECS, summed by
# command name (all containers included: they are host processes), plus
# the guest's CPU split (/proc/stat, steal included) and vda traffic.
S=${1:-60}
snap() {
	for p in /proc/[0-9]*; do
		[ -r $p/stat ] || continue
		c=$(sed 's/.*) //' $p/stat 2>/dev/null | awk '{ print $12 + $13 }')
		w=$(awk '/^write_bytes/ { print $2 }' $p/io 2>/dev/null)
		r=$(awk '/^read_bytes/ { print $2 }' $p/io 2>/dev/null)
		n=$(tr '\0' ' ' < $p/cmdline 2>/dev/null | awk '{
			n = $1; sub(".*/", "", n)
			if (n ~ /^python/) { for (i = 2; i <= NF; i++) if ($i !~ /^-/) { m = $i; sub(".*/", "", m); n = n ":" m; break } }
			print n }')
		[ -n "$n" ] || n=$(cat $p/comm 2>/dev/null)
		echo "${p#/proc/} $n ${c:-0} ${w:-0} ${r:-0}"
	done
}
cpu() { head -1 /proc/stat; }
disk() { awk '$3 == "vda" { print $6, $10 }' /proc/diskstats; }
snap > /tmp/gp0; c0=$(cpu); d0=$(disk)
sleep $S
snap > /tmp/gp1; c1=$(cpu); d1=$(disk)
T=$(getconf CLK_TCK)
echo "== guest CPU over ${S}s (% of all vCPUs)"
echo "$c0 $c1" | awk '{ n = (NF - 2) / 2; t0 = 0; t1 = 0
	for (i = 2; i <= n + 1; i++) { t0 += $i; t1 += $(i + n + 1) }
	split("user nice system idle iowait irq softirq steal", f, " ")
	for (i = 1; i <= 8; i++) printf "%s %.1f  ", f[i], 100 * ($(i + 1 + n + 1) - $(i + 1)) / (t1 - t0); print "" }'
echo "$d0 $d1" | awk -v s=$S '{ printf "== vda: read %.1f MB/s, write %.1f MB/s\n", ($3 - $1) * 512 / s / 1e6, ($4 - $2) * 512 / s / 1e6 }'
echo "== by command: cpu% (of one vCPU), write MB, read MB"
awk -v T=$T -v s=$S 'NR == FNR { c[$1] = $3; w[$1] = $4; r[$1] = $5; next }
	{ dc = $3 - (($1 in c) ? c[$1] : 0); dw = $4 - (($1 in w) ? w[$1] : 0); dr = $5 - (($1 in r) ? r[$1] : 0)
	  C[$2] += dc; W[$2] += dw; R[$2] += dr }
	END { for (k in C) if (C[k] > 0 || W[k] > 0) printf "%7.1f %9.1f %8.1f  %s\n", 100 * C[k] / T / s, W[k] / 1e6, R[k] / 1e6, k }' \
	/tmp/gp0 /tmp/gp1 | sort -rn | head -25

#!/bin/sh
# One counter snapshot: epoch, cp_time, busdma, interrupts.
echo "T $(date +%s)"
echo "CP $(sysctl -n kern.cp_time)"
sysctl hw.busdma 2>/dev/null | grep -E "bounce|edge|skips|bytes" | grep -v -e zone -e trace -e bounce_alignment -e bounce_edge | sed 's/^/B /'
sysctl hw.busdma.zone0.total_bounced 2>/dev/null | sed 's/^/B /'
vmstat -i | awk '/genet|xhci|sdhci/ {print "I", $0}'
sysctl dev.genet.0.tx_sb_copies | sed "s/^/B /"

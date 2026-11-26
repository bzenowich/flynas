# on the Pi: sh discardtest.sh -- discard and write zeroes on the in-kernel vblk
# Needs /mnt/r6/vblk0.raw (8 GB, first 4 GB random) on hammer2 and nvmm-vio.ko.
# Discard 0..2G, write zeroes on an unaligned range inside 2G..4G, then check
# the guest sees zeros there and the data around them unchanged, and that
# two host bulkfree passes give the discarded space back.
cd /vm/netbench; sh netvm.sh down >/dev/null 2>&1
export VBLK=/mnt/r6/vblk0.raw
VNET=1 sh netvm.sh up nvmm 2>&1 | tail -1
K=/vm/qemu-pi/seed/id_guest; GO="-i $K -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
g() { ssh -n $GO -p 2241 alpine@127.0.0.1 "$@"; }
used() { df -m /mnt/r6 | awk 'NR == 2 { print $3 }'; }

g 'doas apk add -q util-linux-misc >/dev/null 2>&1; true'
D=$(g 'for b in /sys/block/vd*; do [ "$(cat $b/serial)" = vblk0 ] && basename $b; done')
echo "dev=$D"
g "q=/sys/block/$D/queue; echo discard_max=\$(cat \$q/discard_max_bytes) granularity=\$(cat \$q/discard_granularity) wzero_max=\$(cat \$q/write_zeroes_max_bytes)"
# reference hashes: 2G..3G and the 64 KB around the write zeroes range
g "doas dd if=/dev/$D bs=1M skip=2048 count=1024 2>/dev/null | sha256sum" > /tmp/dt.ref
g "doas dd if=/dev/$D bs=512 skip=6291448 count=8 2>/dev/null | sha256sum; doas dd if=/dev/$D bs=512 skip=6293509 count=8 2>/dev/null | sha256sum" > /tmp/dt.edge
d0=$(sysctl -n debug.nvmm_vio.blk_discard); z0=$(sysctl -n debug.nvmm_vio.blk_wzero); e0=$(sysctl -n debug.nvmm_vio.blk_err)
u0=$(used)
t0=$(date +%s)
g "doas blkdiscard -o 0 -l 2147483648 /dev/$D && sync" || echo "FAIL: blkdiscard"
t1=$(date +%s)
# write zeroes: 2053 sectors at 3G (the end is neither 4 KB nor 64 KB aligned)
g "doas blkdiscard -z -o $((6291456 * 512)) -l $((2053 * 512)) /dev/$D && sync" || echo "FAIL: blkdiscard -z"
echo "discard 2 GB: $((t1 - t0)) s; blk_discard +$(( $(sysctl -n debug.nvmm_vio.blk_discard) - d0 )) sectors, blk_wzero +$(( $(sysctl -n debug.nvmm_vio.blk_wzero) - z0 )), blk_err +$(( $(sysctl -n debug.nvmm_vio.blk_err) - e0 ))"

[ "$(g "doas dd if=/dev/$D bs=1M count=2048 2>/dev/null | tr -d '\\000' | wc -c")" = 0 ] && echo "PASS: 0..2G reads zeros after discard" || echo "FAIL: 0..2G not zero after discard"
[ "$(g "doas dd if=/dev/$D bs=1M skip=2048 count=1024 2>/dev/null | sha256sum")" = "$(cat /tmp/dt.ref)" ] && echo "PASS: 2G..3G unchanged" || echo "FAIL: 2G..3G changed"
[ "$(g "doas dd if=/dev/$D bs=512 skip=6291456 count=2053 2>/dev/null | tr -d '\\000' | wc -c")" = 0 ] && echo "PASS: write zeroes range reads zeros" || echo "FAIL: write zeroes range not zero"
[ "$(g "doas dd if=/dev/$D bs=512 skip=6291448 count=8 2>/dev/null | sha256sum; doas dd if=/dev/$D bs=512 skip=6293509 count=8 2>/dev/null | sha256sum")" = "$(cat /tmp/dt.edge)" ] && echo "PASS: sectors around write zeroes unchanged" || echo "FAIL: write zeroes touched a neighbour"

sh netvm.sh down >/dev/null 2>&1
hammer2 bulkfree /mnt/r6 >/dev/null; hammer2 bulkfree /mnt/r6 >/dev/null
u1=$(used)
echo "host used: ${u0} MB -> ${u1} MB after 2 bulkfree passes (freed $((u0 - u1)) MB)"

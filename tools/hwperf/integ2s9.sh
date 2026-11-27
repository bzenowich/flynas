#!/bin/sh
exec > /root/hwb/integ2s9.log 2>&1
mkdir -p /t; mount | grep -q " /t " || mount_tmpfs -s 1000m tmpfs /t || exit 1
dd if=/dev/urandom of=/t/r bs=1m count=768 2>/dev/null
R=$(sha256 -q /t/r); echo "ref $R"
for d in da0s9 da1s9; do
  # four copies written at once (oseek in 1 MB units)
  for o in 0 1024 2048 3072; do dd if=/t/r of=/dev/$d bs=1m oseek=$o 2>&1 | tail -1 & done; wait
  for o in 0 1024 2048 3072; do echo "$d raw @${o}M $(dd if=/dev/$d bs=64k iseek=$((o*16)) count=12288 2>/dev/null | sha256 -q)" & done; wait
done
for d in da0s9 da1s9; do
  newfs -U /dev/$d >/dev/null && mkdir -p /m_$d && mount /dev/$d /m_$d
  for i in 1 2 3 4; do cp /t/r /m_$d/f$i & done; wait
done
umount /m_da0s9; umount /m_da1s9; mount /dev/da0s9 /m_da0s9; mount /dev/da1s9 /m_da1s9
for d in da0s9 da1s9; do for i in 1 2 3 4; do echo "$d fs f$i $(sha256 -q /m_$d/f$i)" & done; wait; done
umount /m_da0s9; umount /m_da1s9
sysctl hw.usb.xhci.stream_resets
dmesg | grep -E "uas|xhci:" | grep -v "on usbus0\|7 tags"
echo DONE

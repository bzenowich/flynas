#!/bin/sh
# T5, inside the guest (as root): sequential + random throughput on vdc (raw) and vdd (qcow2),
# then 1 GB of random data written to each, sha256 printed.
for d in vdc vdd; do
  echo "== /dev/$d"
  fio --name=w --filename=/dev/$d --rw=write --bs=1M --size=1G --direct=1 --ioengine=libaio --iodepth=4 2>&1 | grep -E 'WRITE:'
  fio --name=r --filename=/dev/$d --rw=read --bs=1M --size=1G --direct=1 --ioengine=libaio --iodepth=4 2>&1 | grep -E 'READ:'
  fio --name=rr --filename=/dev/$d --rw=randread --bs=4k --size=1G --direct=1 --ioengine=libaio --iodepth=16 --runtime=30 --time_based 2>&1 | grep -E 'IOPS=|READ:'
  fio --name=rw --filename=/dev/$d --rw=randwrite --bs=4k --size=1G --direct=1 --ioengine=libaio --iodepth=16 --runtime=30 --time_based 2>&1 | grep -E 'IOPS=|WRITE:'
  s=$(date +%s); dd if=/dev/zero of=/dev/$d bs=1M count=1024 conv=fsync 2>&1 | tail -1; echo "dd zero write $(( $(date +%s)-s ))s"
  echo 3 > /proc/sys/vm/drop_caches
  s=$(date +%s); dd if=/dev/$d of=/dev/null bs=1M count=1024 2>&1 | tail -1; echo "dd read $(( $(date +%s)-s ))s"
done
echo "== integrity: 1 GB urandom -> /tmp file -> vdc, vdd"
dd if=/dev/urandom of=/tmp/rand bs=1M count=1024 2>/dev/null
sha256sum /tmp/rand
for d in vdc vdd; do dd if=/tmp/rand of=/dev/$d bs=1M conv=fsync 2>/dev/null; done
echo 3 > /proc/sys/vm/drop_caches
for d in vdc vdd; do echo "$d $(dd if=/dev/$d bs=1M count=1024 2>/dev/null | openssl dgst -sha256)"; done
rm -f /tmp/rand

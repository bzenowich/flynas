#!/bin/sh
# #69 remeasure: bench disk, smp 4 / 2 GB, tap + slirp; boot time, usleep cost,
# T6 tcpbench (MTU 1500, 40 MB), T4 xz/gzip.  env PRE=/path.so -> LD_PRELOAD
V="sh /vm/qemu-pi/bin/vm.sh"
SSHO="-i /vm/qemu-pi/seed/id_guest -P 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
echo "== PRE=${PRE:-none} $(uname -v | cut -c1-60)"
ifconfig tap0 >/dev/null 2>&1 || ifconfig tap0 create
X="-drive if=virtio,format=raw,file=/vm/qemu-pi/data/d.raw,cache=none,aio=threads -netdev tap,id=t0,ifname=tap0,script=no,downscript=no -device virtio-net-pci,netdev=t0,mac=52:54:00:77:00:02"
if [ -n "$PRE" ]; then export LD_PRELOAD=$PRE; fi
LIMIT=3000 $V start -k -s 4 -m 2048 -n bench -w 900 -x "$X"; rc=$?
unset LD_PRELOAD
[ $rc = 0 ] || { $V stop; ifconfig tap0 destroy; exit 1; }
ifconfig tap0 inet 10.77.0.1/24 mtu 1500 up
$V ssh 'doas ip link set eth1 mtu 1500 up; doas ip addr add 10.77.0.2/24 dev eth1 2>/dev/null; ip -4 addr show eth1 | grep inet'
echo "== usleep 1000 x100 / usleep 0 x100 / true x100"
$V ssh 'time sh -c "for i in \$(seq 100); do usleep 1000; done"; time sh -c "for i in \$(seq 100); do usleep 0; done"; time sh -c "for i in \$(seq 100); do /bin/true; done"' 2>&1 | grep real
scp $SSHO /vm/qemu-pi/bin/tcpbench.py /vm/qemu-pi/bin/cpubench.sh /vm/qemu-pi/netboot/vmlinuz-virt alpine@127.0.0.1:/tmp/ < /dev/null
for rep in 1 2; do
for dst in 10.77.0.1:tap 10.0.2.2:slirp; do
  ip=${dst%%:*}; lip=$ip; [ $ip = 10.0.2.2 ] && lip=127.0.0.1
  echo "== guest -> host via ${dst##*:}, 40 MB"
  timeout 150 nc -d -l $lip 5001 > /dev/null &
  sleep 1
  $V ssh "timeout 140 python3 /tmp/tcpbench.py send $ip 5001 40" | grep sent
  wait
  echo "== host -> guest via ${dst##*:}, 40 MB"
  if [ $ip = 10.0.2.2 ]; then
    dd if=/dev/zero bs=1m count=40 2>/dev/null | timeout 150 nc -N -l 127.0.0.1 5006 &
    sleep 1
    $V ssh "timeout 140 python3 /tmp/tcpbench.py get 10.0.2.2 5006"
    wait
  else
    $V ssh 'nohup timeout 150 python3 /tmp/tcpbench.py recv 5004 > /tmp/rx.log 2>&1 &'
    sleep 4
    dd if=/dev/zero bs=1m count=40 2>/dev/null | timeout 150 nc -N 10.77.0.2 5004
    sleep 2; $V ssh 'cat /tmp/rx.log' | grep recv
  fi
done
done
echo "== ping host->guest tap, idle"
ping -c 10 -i 0.5 10.77.0.2 | tail -1
echo "== T4"
$V ssh 'for c in "xz -6 -T1" "gzip -6"; do /usr/bin/time -p sh -c "$c -c /tmp/vmlinuz-virt > /tmp/cb.out" 2>&1 | grep real | sed "s/^/$c: /"; done; rm -f /tmp/cb.out'
sysctl hw.sensors.bcmtemp0.temp0
$V stop
ifconfig tap0 destroy
pgrep -l qemu
echo "== end"

#!/bin/sh
# T7 on the Pi (run under pi.lock): fresh guest smp4/2G with slirp forwards
# 3000 (forgejo) and 8080 (vaultwarden), run t7-guest.sh as root, then time
# HTTP from the Pi side and record RSS.
B=/vm/qemu-pi/bin; V="sh $B/vm.sh"
SSHO="-i /vm/qemu-pi/seed/id_guest -P 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
FWD=",hostfwd=tcp:127.0.0.1:3000-:3000,hostfwd=tcp:127.0.0.1:8080-:8080" LIMIT=4200 \
  $V start -s 4 -m 2048 -n t7 -w 1200 || exit 1
scp $SSHO $B/t7-guest.sh alpine@127.0.0.1:/tmp/ < /dev/null
$V ssh 'doas sh /tmp/t7-guest.sh' 2>&1
for u in http://127.0.0.1:3000/ http://127.0.0.1:3000/explore/repos http://127.0.0.1:8080/alive http://127.0.0.1:8080/; do
  for n in 1 2 3; do
    /usr/bin/time -p fetch -q -o /dev/null $u 2>&1 | awk -v u=$u -v n=$n '/real/{print "pi fetch", u, "try", n, $2 "s"}'
  done
done
echo "qemu RSS: $(ps -axo rss,comm | awk '/qemu-system/{print $1/1024 " MB"}')"
top -b -d1 | grep qemu-system
sysctl hw.sensors.bcmtemp0.temp0
$V stop
pgrep -l qemu

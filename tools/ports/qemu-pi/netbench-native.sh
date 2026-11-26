#!/bin/sh
# Host side: bare-Pi network baseline (nc / inetd echo on the Pi, netbench.py
# here), with tools/ports/qemu-pi/pi/netsample.sh counters on the Pi.
cd "$(dirname "$0")/../../.."
O="-F /dev/null -i tools/pisd/id_ed25519 -o ConnectTimeout=10 -o UserKnownHostsFile=tools/pisd/known_hosts"
PI=192.168.25.194; NB=tools/ports/qemu-pi/pi/netbench.py; T=${T:-10}
pi() { ssh -n $O root@$PI "$@"; }
bg() { pi "sh -c '$1 < /dev/null > /dev/null 2>&1 &'"; sleep 1; }
samp() { pi "sh /vm/netbench/netsample.sh $T" & SP=$!; sleep 0.5; }
echo "### native send (host -> Pi nc sink)"
bg "nc -l 5301"; samp; PROTO=raw timeout 60 python3 $NB send $PI 5301 $T; wait $SP; pi 'pkill -x nc'
echo "### native get (Pi -> host)"
pi "sh -c 'nc -l 5302 < /dev/zero > /dev/null 2>&1 &'"; sleep 1; samp; PROTO=raw timeout 60 python3 $NB get $PI 5302 $T; wait $SP; pi 'pkill -x nc'
echo "### native rr (inetd echo)"
pi 'printf "echo stream tcp nowait root internal\n" > /tmp/inetd-nb.conf; inetd -p /tmp/inetd-nb.pid /tmp/inetd-nb.conf'; sleep 1
samp; PROTO=raw timeout 60 python3 $NB rr $PI 7 $T; wait $SP; pi 'pkill -F /tmp/inetd-nb.pid'
for sz in 64 1400; do
	echo "### native udp $sz B"
	bg "nc -u -l 5304"; samp; timeout 60 python3 $NB udp $PI 5304 $T $sz; wait $SP; pi 'pkill -x nc'
done

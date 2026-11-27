#!/bin/sh
# host side: E1 network; Pi runs nativesrv on 5300 (sink/zeros, no disk)
D=$(cd "$(dirname "$0")/../.." && pwd); H=${HWB_OUT:-.}
O="-F /dev/null -i $D/tools/pisd/id_ed25519 -o ConnectTimeout=10 -o UserKnownHostsFile=$D/tools/pisd/known_hosts"
PI=root@192.168.25.194
ssh $O $PI sh -c "'pgrep -x nativesrv >/dev/null || (/root/nativesrv 5300 /tmp >/dev/null 2>&1 &) ; sleep 1; sh /root/hwb/snap.sh'"
echo "RX (host->Pi) $(python3 $D/tools/seafbench/nativeload.py 192.168.25.194 5300 S 4 20)"
ssh $O $PI sh /root/hwb/snap.sh
echo "TX (Pi->host) $(python3 $D/tools/seafbench/nativeload.py 192.168.25.194 5300 G 4 20)"
ssh $O $PI sh /root/hwb/snap.sh
echo "RX1 (host->Pi, 1 stream) $(python3 $D/tools/seafbench/nativeload.py 192.168.25.194 5300 S 1 20)"
ssh $O $PI sh /root/hwb/snap.sh
echo "TX1 (Pi->host, 1 stream) $(python3 $D/tools/seafbench/nativeload.py 192.168.25.194 5300 G 1 20)"
ssh $O $PI sh /root/hwb/snap.sh
ssh $O $PI sh -c "'pkill -x nativesrv'"

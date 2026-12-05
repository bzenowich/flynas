#!/bin/bash
# Host driver: phases at each clock, logging Pi sensors once a second.
cd "$(dirname "$0")/../.."
O="-F /dev/null -i tools/pisd/id_ed25519 -o ConnectTimeout=10 -o UserKnownHostsFile=tools/pisd/known_hosts"
PI=root@192.168.25.194; P=${PHASE:-360}; C=${COOL:-120}
pi() { ssh $O $PI sh /root/psu/pi-load.sh "$@"; }
mark() { echo "$(date +%s) $*" | tee -a /tmp/claude-1000/psu-phases.log; ssh $O $PI "echo '# $(date +%s) $*' >> /root/psu/mon.log"; }
scp $O tools/psutest/pi-load.sh $PI:/root/psu/pi-load.sh
pi mon-start; mark idle; sleep $C
for f in ${CLOCKS:-1200 1500}; do
  pi mhz $f
  mark "cpu $f"; pi cpu $P $f; sleep $P; pi stop
  mark "cool $f"; sleep $C
  mark "full $f"; pi cpu $P $f; pi disk x $f
  timeout $P bash -c "head -c 100G /dev/zero | ssh $O -c chacha20-poly1305@openssh.com $PI 'cat > /dev/null'" 2>/dev/null
  pi stop; mark "cool $f"; sleep $C
done
pi mhz 1200; mark end; pi mon-stop

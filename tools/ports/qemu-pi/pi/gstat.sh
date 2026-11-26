#!/bin/sh
# gstat.sh: netvm.sh guest counters (interrupts, eth1, UDP) + Pi tap60/bridge.
K=/vm/qemu-pi/seed/id_guest
ssh -n -i $K -p 2241 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR alpine@127.0.0.1 '
grep -E "virtio|IPI|arch_timer|GICv2" /proc/interrupts | awk "{s=0; for(i=2;i<=5;i++) s+=\$i; print \"girq\", \$NF, \$(NF-1), s}"
ip -s link show eth1 | awk "/RX:/{getline; print \"geth1_rx\", \$2, \$4, \$5} /TX:/{getline; print \"geth1_tx\", \$2, \$4, \$5}"
awk "/^Udp:/{if(h){print \"gudp\", \$2, \$3, \$4, \$6} h=1}" /proc/net/snmp
head -1 /proc/stat'
netstat -I tap60 -d -n | awk 'NR==2{print "tap60", "ipkts", $5, "ierrs", $6, "opkts", $8, "oerrs", $9, "drop", $NF}'
netstat -I genet0 -d -n | awk 'NR==2{print "genet0", "ipkts", $5, "ierrs", $6, "idrop", $7, "opkts", $8, "drop", $NF}'
sysctl net.link.ifqmaxlen 2>/dev/null

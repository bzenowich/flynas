#!/bin/sh
# bench.sh LABEL COMM PORT put|get THREADS SECS SIZE [PREFIX]
# Runs lsload from the host over the LAN against a langstudy server on the Pi
# while lsprof.sh samples the server process COMM's CPU on the Pi. Take the Pi lock
# (mkdir /root/PI-LOCK) first. Output: scratchpad/ls/res/LABEL.txt
cd /home/bz/code/flynas/dfly
O="-F /dev/null -i tools/pisd/id_ed25519 -o ConnectTimeout=10 -o UserKnownHostsFile=tools/pisd/known_hosts"
PI=root@192.168.25.194
R=${RES:-/tmp/claude-1000/-home-bz-code-flynas/d9e0ebb2-9b16-4c12-9275-a6eb2e0b3ac0/scratchpad/ls}
L=$1; C=$2; shift 2; mkdir -p $R/res
P=$(( $4 - 6 ))
echo "(sleep 3; sh /root/ls/lsprof.sh $P $C > /root/ls/prof-$L.txt 2>&1) > /dev/null 2>&1 < /dev/null &" | ssh $O $PI sh
${LSLOAD:-$R/lsload-host} 192.168.25.194:"$@" > $R/res/$L.txt 2>&1
sleep 1
ssh $O $PI "cat /root/ls/prof-$L.txt; df -m /data/r6pi | tail -1" >> $R/res/$L.txt
cat $R/res/$L.txt

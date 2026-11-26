#!/bin/sh
# Host side: the same tests against the netvm.sh guest through the pf
# forward (genet0:5401 -> 10.77.0.60), plus guest-side interrupt counts.
cd "$(dirname "$0")/../../.."
O="-F /dev/null -i tools/pisd/id_ed25519 -o ConnectTimeout=10 -o UserKnownHostsFile=tools/pisd/known_hosts"
PI=192.168.25.194; NB=tools/ports/qemu-pi/pi/netbench.py; T=${T:-10}; P=5401
pi() { ssh -n $O root@$PI "$@"; }
G='ssh -n -i /vm/qemu-pi/seed/id_guest -p 2241 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR alpine@127.0.0.1'
gi() {	# the Pi's root shell is csh: feed the command to sh on stdin
	ssh $O root@$PI sh <<'EOF'
ssh -n -i /vm/qemu-pi/seed/id_guest -p 2241 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR alpine@127.0.0.1 "grep -E 'virtio1|virtio2|IPI0|IPI1|arch_timer' /proc/interrupts | awk '{s=0; for(i=2;i<=5;i++) s+=\$i; print (\$1 ~ /IPI/ ? \$1 : \$NF), s}'; head -1 /proc/stat"
EOF
}
samp() { pi "sh /vm/netbench/netsample.sh $T" & SP=$!; sleep 0.5; }
run() {	# run LABEL CMD...
	echo "### guest $1"; shift
	gi > /tmp/gi0.$$; samp; timeout 60 "$@"; wait $SP; gi > /tmp/gi1.$$
	paste /tmp/gi0.$$ /tmp/gi1.$$ | awk -v s=$T '$1=="cpu"{u=($13+$15)-($2+$4); sy=$17-$6; si=($19+$20)-($8+$9); id=$16-$5; t=u+sy+si+id; if(t>0) printf "  guest cpu: user %.0f%% sys %.0f%% irq+softirq %.0f%% idle %.0f%%\n",100*u/t,100*sy/t,100*si/t,100*id/t; next} $4>$2{printf "  guest irq %s/s %d\n",$1,($4-$2)/s}'
}
run send python3 $NB send $PI $P $T
run get python3 $NB get $PI $P $T
run rr python3 $NB rr $PI $P $T
for sz in 64 1400; do
	run "udp $sz B" python3 $NB udp $PI $P $T $sz
	sleep 3; pi "$G 'tail -1 /tmp/nb.log'"
done
rm -f /tmp/gi0.$$ /tmp/gi1.$$

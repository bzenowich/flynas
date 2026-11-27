#!/bin/sh
# boot.sh IMG [KERNEL.bin]: optionally install KERNEL.bin as FAT IMG (only kernel8-test.img allowed),
# point config.txt at IMG, reboot, wait for ssh and the VM to go idle.
D=$(cd "$(dirname "$0")/../.." && pwd)
O="-F /dev/null -i $D/tools/pisd/id_ed25519 -o ConnectTimeout=10 -o UserKnownHostsFile=$D/tools/pisd/known_hosts"
P=root@192.168.25.194
IMG=$1; K=$2
ssh $O $P sh -c "'[ \"\$(cat /root/PI-LOCK/owner)\" = hwperf ] || exit 1; mount | grep -q /boot/firmware || mount_msdos /dev/mmcsd0s1 /boot/firmware'" || { echo "no lock"; exit 1; }
if [ -n "$K" ]; then
  [ "$IMG" = kernel8-test.img ] || { echo "refusing to overwrite $IMG"; exit 1; }
  ssh $O $P "cat > /boot/firmware/$IMG.new" < $K
  [ "$(ssh $O $P md5 -q /boot/firmware/$IMG.new)" = "$(md5sum < $K | cut -d' ' -f1)" ] || { echo md5; exit 1; }
  ssh $O $P mv /boot/firmware/$IMG.new /boot/firmware/$IMG
fi
ssh $O $P sh -c "'cd /boot/firmware && test -f $IMG && sed -i \"\" \"s/^kernel=.*/kernel=$IMG/\" config.txt && grep ^kernel= config.txt && shutdown -r now'" >/dev/null
sleep 60
for i in $(seq 40); do ssh $O $P uname -v 2>/dev/null && break; sleep 10; done
sleep 60
for i in $(seq 40); do c=$(ssh $O $P sh -c "'top -b -d2 2 | grep qemu-system | tail -1'" | awk '{print int($10)}'); [ -n "$c" ] && [ "$c" -lt 10 ] && break; sleep 15; done
echo "qemu idle ($c%)"

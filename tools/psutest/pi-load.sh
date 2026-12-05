#!/bin/sh
# Runs ON the Pi. pi-load.sh mon-start|mon-stop|cpu|disk|stop|mhz N
D=/root/psu; mkdir -p $D
case "$1" in
mon-start)
  nohup sh -c 'while :; do echo "$(date +%s) $(sysctl -n dev.bcmmbox.0.arm_mhz) $(sysctl -n dev.bcmmbox.0.throttled) $(sysctl -n hw.sensors.bcmtemp0.temp0 | cut -d" " -f1) $(sysctl -n vm.loadavg | cut -d" " -f2)"; sleep 1; done' >> $D/mon.log 2>&1 &
  echo $! > $D/mon.pid ;;
mon-stop) kill $(cat $D/mon.pid) ;;
cpu)   # 4 cores of NEON ChaCha20-Poly1305, $2 seconds
  nohup /usr/local/bin/openssl3 speed -multi 4 -seconds "$2" -bytes 16384 \
      -evp chacha20-poly1305 > $D/cpu-$3-$(date +%s).log 2>&1 &
  echo $! >> $D/load.pids ;;
disk)  # SSD writes to the scratch slices (s9) of all four disks, looped
  for d in da0 da1 da2 da3; do
    nohup sh -c "while :; do dd if=/dev/zero of=/dev/${d}s9 bs=1m count=4096 2>&1 | tail -1; done" >> $D/disk-$3.log 2>&1 &
    echo $! >> $D/load.pids
  done ;;
stop)
  [ -f $D/load.pids ] && kill $(cat $D/load.pids) 2>/dev/null; rm -f $D/load.pids
  sleep 1; pkill -x openssl3; pkill -x dd; true ;;
mhz) sysctl dev.bcmmbox.0.arm_mhz="$2" ;;
esac

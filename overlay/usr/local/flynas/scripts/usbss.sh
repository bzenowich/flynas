#!/bin/sh
#
# usbss.sh — bring USB 3 disks that came up at USB 2 speed back to
# SuperSpeed by power-cycling their hub port.
#
# A USB 3 hub is two hubs in one: a USB 2 half and a SuperSpeed half
# with the same port numbers.  When a drive's SuperSpeed link does not
# train (hub powered after the Pi booted, a marginal cable, ...), the
# drive attaches to the USB 2 half instead: umass(4) at 40 MB/s instead
# of uas(4) at 500.  A reboot does not fix it; cutting the port's power
# does (the hub's physical switches, or ClearPortFeature(PORT_POWER) on
# both halves, which this script sends with usbconfig do_request).
#
# Safety:
#   - Refuses while any file system on a USB disk (/dev/da*, /dev/serno/*)
#     is mounted: cutting the power is a hot unplug.  A multi-disk
#     hammer2 mount lists only its first member, so the check is "any",
#     not per disk.  -f overrides.
#   - Acts only on the USB IDs in usbss_ids (known USB 3 bridges), and
#     on each hub port at most usbss_tries times per boot, so a USB
#     2-only device can not make it cycle forever.
#
# Usage: usbss.sh [-n] [-f] [-s settle_seconds]
#   -n  report only
#   -f  cycle even if USB disks are mounted
#   -s  seconds to wait first, for sibling drives to finish attaching
#
# rc.conf (read here, also by rc.d/flusbss):
#   usbss_ids="0x152d:0xa578 0x152d:0x0578"   # vendor:product to act on
#   usbss_tries="3"                           # per hub port per boot
#
# Run at boot by rc.d/flusbss (before flvolumes) and on each umass
# attach by /usr/local/etc/devd/flusbss.conf.  Logs via logger -t usbss.

PATH=/sbin:/bin:/usr/sbin:/usr/bin
[ -r /etc/rc.conf ] && . /etc/rc.conf
IDS="${usbss_ids:-0x152d:0xa578 0x152d:0x0578}"
TRIES="${usbss_tries:-3}"
REPORT=0; FORCE=0; SETTLE=0
STATE=/var/run/usbss.tries
LOCK=/var/run/usbss.lock

while getopts nfs: o; do
    case $o in
    n) REPORT=1 ;;
    f) FORCE=1 ;;
    s) SETTLE=$OPTARG ;;
    *) echo "usage: usbss.sh [-n] [-f] [-s settle]" >&2; exit 2 ;;
    esac
done

log() {
    echo "usbss: $*"
    logger -t usbss "$*"
}

# speed <ugenB.A>: SUPER, HIGH, FULL, ... from usbconfig
speed() {
    usbconfig -d "$1" 2>/dev/null | sed -n 's/.*spd=\([A-Z]*\).*/\1/p'
}

# field <string> <key>: value of key=value in a %location/%pnpinfo string
field() {
    echo "$1" | tr ' ' '\n' | sed -n "s/^$2=//p"
}

# slow_disks: one line "ugen hubugen port vendor:product drv" for each
# listed USB 3 bridge that is attached below SuperSpeed.
slow_disks() {
    for d in $(sysctl -N dev.umass dev.uas 2>/dev/null |
               sed -n 's/\.%location$//p'); do
        loc=$(sysctl -n "$d.%location" 2>/dev/null) || continue
        pnp=$(sysctl -n "$d.%pnpinfo" 2>/dev/null) || continue
        id="$(field "$pnp" vendor):$(field "$pnp" product)"
        case " $IDS " in *" $id "*) ;; *) continue ;; esac
        ugen=$(field "$loc" ugen)
        [ "$(speed "$ugen")" = SUPER ] && continue
        bus=$(field "$loc" bus)
        echo "$ugen ugen$bus.$(field "$loc" hubaddr) $(field "$loc" port) $id ${d#dev.}"
    done | sort -u
}

# ndisks: how many listed USB 3 bridges are attached (any speed)
ndisks() {
    for d in $(sysctl -N dev.umass dev.uas 2>/dev/null |
               sed -n 's/\.%location$//p'); do
        pnp=$(sysctl -n "$d.%pnpinfo" 2>/dev/null) || continue
        id="$(field "$pnp" vendor):$(field "$pnp" product)"
        case " $IDS " in *" $id "*) echo x ;; esac
    done | wc -l | tr -d ' '
}

# ss_twin <hubugen>: the SuperSpeed hub on the same bus with the same
# vendor:product family (same vendor ID), i.e. the other half of a USB 3
# hub.  Prints nothing if the hub has no SuperSpeed half.
hubs() {	# "ugen vendor" for every non-root hub
    for h in $(sysctl -N dev.uhub 2>/dev/null | sed -n 's/\.%location$//p'); do
        echo "$(field "$(sysctl -n $h.%location)" ugen)" \
             "$(field "$(sysctl -n $h.%pnpinfo)" vendor)"
    done
}
ss_twin() {
    hv=$(hubs | awk -v u="$1" '$1 == u { print $2 }')
    [ -n "$hv" ] || return
    hubs | while read u v; do
        [ "$u" = "$1" ] && continue
        [ "${u%%.*}" = "${1%%.*}" ] || continue	# same bus
        [ "$v" = "$hv" ] || continue
        [ "$(speed "$u")" = SUPER ] && { echo "$u"; break; }
    done
}

# da_of <umass.N|uas.N>: daX for the log, from the CAM bus list
da_of() {
    case $1 in
    umass.*) sim="umass-sim${1#umass.}" ;;
    *)       sim="uas${1#uas.}" ;;
    esac
    camcontrol devlist -v 2>/dev/null |
        awk -v s="$sim" '$1 ~ /^scbus/ { on = ($3 == s) } on && /\(/ {
            gsub(/.*\(|\).*/, ""); n = split($0, a, ","); for (i = 1; i <= n; i++)
            if (a[i] ~ /^da/) print a[i] }' | head -1
}

port_power() {	# <hubugen> <port> <on|off>
    if [ "$3" = off ]; then
        usbconfig -d "$1" do_request 0x23 1 8 "$2" 0 > /dev/null
    else
        usbconfig -d "$1" do_request 0x23 3 8 "$2" 0 > /dev/null
    fi
}

mkdir "$LOCK" 2>/dev/null || { echo "usbss: already running"; exit 0; }
trap 'rmdir "$LOCK" 2>/dev/null' EXIT
trap 'exit 1' INT TERM
[ "$SETTLE" -gt 0 ] 2>/dev/null && sleep "$SETTLE"

SLOW=$(slow_disks)
NBEFORE=$(ndisks)
if [ -z "$SLOW" ]; then
    echo "usbss: all listed USB 3 disks are at SuperSpeed"
    exit 0
fi
echo "$SLOW" | while read ugen hub port id drv; do
    log "$ugen ($id, $drv $(da_of $drv)) is at $(speed $ugen) speed on $hub port $port"
done
[ $REPORT = 1 ] && exit 1

if [ $FORCE = 0 ] && mount | grep -Eq '^/dev/(da[0-9]|serno/)'; then
    log "not cycling: file systems on USB disks are mounted (unmount them or use -f)"
    exit 1
fi

touch "$STATE"
echo "$SLOW" | while read ugen hub port id drv; do
    key="$hub:$port"
    n=$(grep -c "^$key\$" "$STATE")
    if [ "$n" -ge "$TRIES" ]; then
        log "$hub port $port: already cycled $n times this boot, giving up"
        continue
    fi
    echo "$key" >> "$STATE"
    twin=$(ss_twin "$hub")
    if [ -z "$twin" ]; then
        log "$hub has no SuperSpeed half; nothing to do for port $port"
        continue
    fi
    log "power-cycling port $port on $hub and $twin (try $((n + 1))/$TRIES)"
    port_power "$twin" "$port" off
    port_power "$hub" "$port" off
    sleep 2
    port_power "$twin" "$port" on
    port_power "$hub" "$port" on
done

# Give the drives time to re-enumerate (all of them back, none slow;
# a drive that is still attaching is in neither list), then report.
i=0
while [ $i -lt 20 ]; do
    sleep 1
    i=$((i + 1))
    [ "$(ndisks)" -ge "$NBEFORE" ] && [ -z "$(slow_disks)" ] && break
done
NAFTER=$(ndisks)
if [ "$NAFTER" -lt "$NBEFORE" ]; then
    log "only $NAFTER of $NBEFORE listed USB 3 disks are back after ${i}s"
    exit 1
fi
LEFT=$(slow_disks)
if [ -z "$LEFT" ]; then
    log "all listed USB 3 disks are at SuperSpeed after ${i}s"
    exit 0
fi
echo "$LEFT" | while read ugen hub port id drv; do
    log "$ugen ($drv) still at $(speed $ugen) speed on $hub port $port"
done
exit 1
